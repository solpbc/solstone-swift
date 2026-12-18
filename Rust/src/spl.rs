// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

//! C-ABI FFI shims wrapping [`spl_client::abi`] plus the Apple NAT64
//! `getaddrinfo(AI_DEFAULT)` host resolver hook.

#[cfg(any(target_vendor = "apple", test))]
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::ptr;
use std::slice;

mod connection;
mod enrollment;
mod movement;

use spl_client::abi;
use zeroize::{Zeroize, Zeroizing};

const INVALID_INPUT_NULL_JSON: &[u8] =
    br#"{"ok":false,"error":{"code":"invalid_input","message":"null pointer with nonzero length"}}"#;
const INTERNAL_PANIC_JSON: &[u8] =
    br#"{"ok":false,"error":{"code":"internal_panic","message":"internal error"}}"#;

/// Exact-sized owned byte buffer returned across the C ABI (matches `spl_client_ffi.h`).
#[repr(C)]
pub struct SplBytes {
    pub ptr: *mut u8,
    pub len: usize,
}

fn into_spl_bytes(mut buf: Zeroizing<Vec<u8>>) -> SplBytes {
    let len = buf.len();
    if len == 0 {
        return SplBytes {
            ptr: ptr::null_mut(),
            len: 0,
        };
    }
    let mut boxed = vec![0u8; len].into_boxed_slice();
    boxed.copy_from_slice(&buf);
    buf.zeroize();
    let raw = Box::into_raw(boxed) as *mut u8;
    SplBytes { ptr: raw, len }
}

fn static_err_bytes(bytes: &'static [u8]) -> SplBytes {
    into_spl_bytes(Zeroizing::new(bytes.to_vec()))
}

fn catch_ffi(f: impl FnOnce() -> Zeroizing<Vec<u8>>) -> SplBytes {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(buf) => into_spl_bytes(buf),
        Err(_) => static_err_bytes(INTERNAL_PANIC_JSON),
    }
}

/// # Safety
/// For `len > 0`, `ptr` must point to `len` readable bytes for the duration of the call.
unsafe fn slice_from_ffi<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], SplBytes> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(static_err_bytes(INVALID_INPUT_NULL_JSON));
    }
    // SAFETY: caller upholds non-null readable buffer of `len` bytes for the call duration.
    Ok(unsafe { slice::from_raw_parts(ptr, len) })
}

fn zeroize_box_slice(boxed: &mut Box<[u8]>) {
    boxed.zeroize();
}

fn zeroize_and_drop_box(mut boxed: Box<[u8]>) {
    zeroize_box_slice(&mut boxed);
    drop(boxed);
}

/// Zeroize and free an `SplBytes` buffer returned by any `spl_*` function.
///
/// # Safety
/// `bytes` must have been returned by a function in this module and freed at most once,
/// or have `ptr == NULL || len == 0` (which is a safe no-op).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn spl_bytes_free(bytes: SplBytes) {
    if bytes.ptr.is_null() || bytes.len == 0 {
        return;
    }
    // SAFETY: `into_spl_bytes` allocated an exact-sized `Box<[u8]>` of length `bytes.len`.
    let raw_slice = ptr::slice_from_raw_parts_mut(bytes.ptr, bytes.len);
    let boxed = unsafe { Box::from_raw(raw_slice) };
    zeroize_and_drop_box(boxed);
}

// ---------------------------------------------------------------------------
// Apple NAT64 host resolver (pure ordering helper + Darwin getaddrinfo hook)
// ---------------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", test))]
fn is_loopback_host(host: &str) -> bool {
    let trimmed = host.trim();
    if trimmed.eq_ignore_ascii_case("localhost") {
        return true;
    }
    let unbracketed = trimmed
        .strip_prefix('[')
        .and_then(|rest| rest.strip_suffix(']'))
        .unwrap_or(trimmed);
    unbracketed
        .parse::<IpAddr>()
        .is_ok_and(|ip| ip.is_loopback())
}

/// Order resolved socket addresses according to Apple NAT64 / RFC 6724 rules:
/// - Loopback literals (`127.0.0.1`, `::1`, `localhost`) pass straight through.
/// - Non-loopback IPv4 literals discard IPv4-mapped `::ffff:*` entries and place
///   synthesized NAT64 IPv6 addresses ahead of IPv4 addresses.
/// - DNS hostnames and IPv6 literals preserve Darwin's native RFC 6724 order.
#[cfg(any(target_vendor = "apple", test))]
pub(crate) fn order_resolved_addrs(host: &str, raw_addrs: Vec<SocketAddr>) -> Vec<SocketAddr> {
    if is_loopback_host(host) {
        return raw_addrs;
    }
    let is_non_loopback_v4 = host
        .parse::<Ipv4Addr>()
        .is_ok_and(|ipv4| !ipv4.is_loopback());
    if !is_non_loopback_v4 {
        return raw_addrs;
    }
    let mut nat64_v6 = Vec::new();
    let mut v4_addrs = Vec::new();
    for addr in raw_addrs {
        match addr {
            SocketAddr::V6(v6) => {
                if v6.ip().to_ipv4_mapped().is_some() {
                    continue;
                }
                if !nat64_v6.contains(&addr) {
                    nat64_v6.push(addr);
                }
            }
            SocketAddr::V4(_) => {
                if !v4_addrs.contains(&addr) {
                    v4_addrs.push(addr);
                }
            }
        }
    }
    nat64_v6.extend(v4_addrs);
    nat64_v6
}

#[cfg(target_vendor = "apple")]
mod darwin_resolver {
    use std::ffi::CString;
    use std::io;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};
    use std::ptr;
    use std::sync::{Arc, Once};

    use spl_client::HostResolver;

    use super::{is_loopback_host, order_resolved_addrs};

    pub(super) struct DarwinNat64Resolver;

    pub(super) fn socket_addr_from_in6(sin6: &libc::sockaddr_in6) -> SocketAddrV6 {
        let ip = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
        let p = u16::from_be(sin6.sin6_port);
        SocketAddrV6::new(ip, p, u32::from_be(sin6.sin6_flowinfo), sin6.sin6_scope_id)
    }

    impl HostResolver for DarwinNat64Resolver {
        fn resolve(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
            let trimmed = host.trim();
            let unbracketed = trimmed
                .strip_prefix('[')
                .and_then(|rest| rest.strip_suffix(']'))
                .unwrap_or(trimmed);

            if is_loopback_host(trimmed) {
                if let Ok(ip) = unbracketed.parse::<IpAddr>() {
                    return Ok(vec![SocketAddr::new(ip, port)]);
                }
                return Ok(vec![
                    SocketAddr::from((Ipv4Addr::LOCALHOST, port)),
                    SocketAddr::from((Ipv6Addr::LOCALHOST, port)),
                ]);
            }

            // Plain non-loopback IPv6 literals (with or without brackets) bypass getaddrinfo.
            if let Ok(v6) = unbracketed.parse::<Ipv6Addr>() {
                return Ok(vec![SocketAddr::new(IpAddr::V6(v6), port)]);
            }

            let is_zoned_v6 = unbracketed
                .split_once('%')
                .is_some_and(|(addr, zone)| !zone.is_empty() && addr.parse::<Ipv6Addr>().is_ok());

            let non_loopback_v4 = unbracketed
                .parse::<Ipv4Addr>()
                .ok()
                .filter(|ip| !ip.is_loopback());
            let flags = if is_zoned_v6 {
                libc::AI_NUMERICHOST
            } else if non_loopback_v4.is_some() {
                libc::AI_DEFAULT
            } else {
                libc::AI_ADDRCONFIG
            };

            let c_host = CString::new(unbracketed)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "host contains NUL"))?;
            let c_port = CString::new(port.to_string()).map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidInput, "port formatting failed")
            })?;

            let mut hints: libc::addrinfo = unsafe { std::mem::zeroed() };
            hints.ai_family = libc::AF_UNSPEC;
            hints.ai_socktype = libc::SOCK_STREAM;
            hints.ai_flags = flags;

            let mut res: *mut libc::addrinfo = ptr::null_mut();
            let rc =
                unsafe { libc::getaddrinfo(c_host.as_ptr(), c_port.as_ptr(), &hints, &mut res) };
            if rc != 0 {
                if let Some(v4) = non_loopback_v4 {
                    return Ok(vec![SocketAddr::from((v4, port))]);
                }
                return Err(io::Error::other(format!("getaddrinfo failed ({rc})")));
            }

            let mut raw = Vec::new();
            let mut cur = res;
            while !cur.is_null() {
                // SAFETY: `getaddrinfo` returned a valid linked list until `res` is freed below.
                let info = unsafe { &*cur };
                if !info.ai_addr.is_null() {
                    if info.ai_family == libc::AF_INET
                        && (info.ai_addrlen as usize) >= std::mem::size_of::<libc::sockaddr_in>()
                    {
                        let sin = unsafe { &*(info.ai_addr as *const libc::sockaddr_in) };
                        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                        let p = u16::from_be(sin.sin_port);
                        raw.push(SocketAddr::V4(SocketAddrV4::new(ip, p)));
                    } else if info.ai_family == libc::AF_INET6
                        && (info.ai_addrlen as usize) >= std::mem::size_of::<libc::sockaddr_in6>()
                    {
                        let sin6 = unsafe { &*(info.ai_addr as *const libc::sockaddr_in6) };
                        raw.push(SocketAddr::V6(socket_addr_from_in6(sin6)));
                    }
                }
                cur = info.ai_next;
            }
            // SAFETY: `res` came from a successful `getaddrinfo` call.
            unsafe { libc::freeaddrinfo(res) };

            let mut ordered = order_resolved_addrs(unbracketed, raw);
            if let Some(v4) = non_loopback_v4 {
                let raw_v4 = SocketAddr::from((v4, port));
                if !ordered.contains(&raw_v4) {
                    ordered.push(raw_v4);
                }
            }
            if ordered.is_empty() {
                return Err(io::Error::new(
                    io::ErrorKind::AddrNotAvailable,
                    "host resolution returned no addresses",
                ));
            }
            Ok(ordered)
        }
    }

    static REGISTER_ONCE: Once = Once::new();

    pub(super) fn ensure_registered() {
        REGISTER_ONCE.call_once(|| {
            spl_client::register_host_resolver(Some(Arc::new(DarwinNat64Resolver)));
        });
    }
}

fn ensure_apple_host_resolver() {
    #[cfg(target_vendor = "apple")]
    darwin_resolver::ensure_registered();
}

// ---------------------------------------------------------------------------
// 1..8: Pure helpers
// ---------------------------------------------------------------------------

macro_rules! ffi_json_entry {
    ($fn_name:ident, $abi_fn:path) => {
        /// # Safety
        /// For `req_len > 0`, `req_json` must point to `req_len` readable bytes.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $fn_name(req_json: *const u8, req_len: usize) -> SplBytes {
            let slice = match unsafe { slice_from_ffi(req_json, req_len) } {
                Ok(s) => s,
                Err(err) => return err,
            };
            catch_ffi(|| $abi_fn(slice))
        }
    };
    (network $fn_name:ident, $abi_fn:path) => {
        /// # Safety
        /// For `req_len > 0`, `req_json` must point to `req_len` readable bytes.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $fn_name(req_json: *const u8, req_len: usize) -> SplBytes {
            ensure_apple_host_resolver();
            let slice = match unsafe { slice_from_ffi(req_json, req_len) } {
                Ok(s) => s,
                Err(err) => return err,
            };
            catch_ffi(|| $abi_fn(slice))
        }
    };
}

macro_rules! ffi_session_json_entry {
    ($fn_name:ident, $abi_fn:path) => {
        /// # Safety
        /// For `req_len > 0`, `req_json` must point to `req_len` readable bytes.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $fn_name(
            session_id: u64,
            req_json: *const u8,
            req_len: usize,
        ) -> SplBytes {
            let slice = match unsafe { slice_from_ffi(req_json, req_len) } {
                Ok(s) => s,
                Err(err) => return err,
            };
            catch_ffi(|| $abi_fn(session_id, slice))
        }
    };
    (network $fn_name:ident, $abi_fn:path) => {
        /// # Safety
        /// For `req_len > 0`, `req_json` must point to `req_len` readable bytes.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $fn_name(
            session_id: u64,
            req_json: *const u8,
            req_len: usize,
        ) -> SplBytes {
            ensure_apple_host_resolver();
            let slice = match unsafe { slice_from_ffi(req_json, req_len) } {
                Ok(s) => s,
                Err(err) => return err,
            };
            catch_ffi(|| $abi_fn(session_id, slice))
        }
    };
}

ffi_json_entry!(spl_derive_mark, abi::derive_mark);
ffi_json_entry!(spl_parse_pair_link, abi::parse_pair_link);
ffi_json_entry!(spl_generate_csr, abi::generate_csr);
ffi_json_entry!(spl_extract_ca_jid, abi::extract_ca_jid);
ffi_json_entry!(spl_cert_chain_fingerprints, abi::cert_chain_fingerprints);
ffi_json_entry!(spl_verify_key_binding, abi::verify_key_binding);
ffi_json_entry!(spl_parse_relay_token_claims, abi::parse_relay_token_claims);
ffi_json_entry!(spl_validate_relay_access, abi::validate_relay_access);

// ---------------------------------------------------------------------------
// 9..12: Pairing, enrollment & relay token refresh
// ---------------------------------------------------------------------------

ffi_json_entry!(network spl_pair_start, abi::pair_start);

#[unsafe(no_mangle)]
pub extern "C" fn spl_pair_cancel(op_id: u64) -> SplBytes {
    catch_ffi(|| abi::pair_cancel(op_id))
}

ffi_json_entry!(network spl_enroll_device, abi::enroll_device);
ffi_json_entry!(network spl_refresh_device_token, abi::refresh_device_token);

// ---------------------------------------------------------------------------
// 13..33: Persistent session, loopback bridge, streaming HTTP & events
// ---------------------------------------------------------------------------

ffi_json_entry!(network spl_session_create, abi::session_create);
ffi_session_json_entry!(network spl_session_connect, abi::session_connect);

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_destroy(session_id: u64) -> SplBytes {
    catch_ffi(|| abi::session_destroy(session_id))
}

ffi_session_json_entry!(spl_session_update_endpoints, abi::session_update_endpoints);
ffi_session_json_entry!(spl_session_update_relay, abi::session_update_relay);
ffi_session_json_entry!(spl_session_set_keepalive, abi::session_set_keepalive);
ffi_session_json_entry!(network spl_session_request_reconnect, abi::session_request_reconnect);
ffi_session_json_entry!(network spl_session_request_upgrade, abi::session_request_upgrade);
ffi_session_json_entry!(spl_session_start_bridge, abi::session_start_bridge);

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_stop_bridge(session_id: u64) -> SplBytes {
    catch_ffi(|| abi::session_stop_bridge(session_id))
}

ffi_session_json_entry!(spl_session_request, abi::session_request);
ffi_session_json_entry!(spl_stream_open, abi::stream_open);

/// # Safety
/// For `bytes_len > 0`, `bytes` must point to `bytes_len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn spl_stream_write(
    stream_handle: u64,
    bytes: *const u8,
    bytes_len: usize,
) -> SplBytes {
    let slice = match unsafe { slice_from_ffi(bytes, bytes_len) } {
        Ok(s) => s,
        Err(err) => return err,
    };
    catch_ffi(|| abi::stream_write(stream_handle, slice))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_stream_finish_write(stream_handle: u64) -> SplBytes {
    catch_ffi(|| abi::stream_finish_write(stream_handle))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_stream_read(stream_handle: u64) -> SplBytes {
    catch_ffi(|| abi::stream_read(stream_handle))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_stream_cancel(stream_handle: u64) -> SplBytes {
    catch_ffi(|| abi::stream_cancel(stream_handle))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_status(session_id: u64, now_unix_ms: i64) -> SplBytes {
    catch_ffi(|| abi::session_status(session_id, now_unix_ms))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_is_transferring(
    session_id: u64,
    quiet_ms: u64,
    pending_limit_ms: u64,
) -> SplBytes {
    catch_ffi(|| abi::session_is_transferring(session_id, quiet_ms, pending_limit_ms))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_poll_events(session_id: u64, max_events: usize) -> SplBytes {
    catch_ffi(|| abi::session_poll_events(session_id, max_events))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_wait_events(
    session_id: u64,
    max_events: usize,
    timeout_ms: u64,
) -> SplBytes {
    catch_ffi(|| abi::session_wait_events(session_id, max_events, timeout_ms))
}

#[unsafe(no_mangle)]
pub extern "C" fn spl_session_shutdown(session_id: u64) -> SplBytes {
    catch_ffi(|| abi::session_shutdown(session_id))
}

/// Return only routing eligibility. Authentication still belongs to the relay
/// and the journal. No token or parsing diagnostic crosses back to the caller.
///
/// # Safety
/// The caller lends four readable, immutable buffers until return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_check_relay_route(
    ca: *const u8,
    ca_len: usize,
    jid: *const u8,
    jid_len: usize,
    origin: *const u8,
    origin_len: usize,
    bundle: *const u8,
    bundle_len: usize,
    now: u64,
) -> i32 {
    if ca.is_null()
        || jid.is_null()
        || origin.is_null()
        || bundle.is_null()
        || !(1..=65535).contains(&ca_len)
        || jid_len != 36
        || !(1..=255).contains(&origin_len)
        || !(1..=65535).contains(&bundle_len)
    {
        return 0;
    }
    std::panic::catch_unwind(|| {
        // SAFETY: bounded non-null inputs borrowed for the duration of this call.
        let (ca, jid, origin, bundle) = unsafe {
            (
                slice::from_raw_parts(ca, ca_len),
                slice::from_raw_parts(jid, jid_len),
                slice::from_raw_parts(origin, origin_len),
                slice::from_raw_parts(bundle, bundle_len),
            )
        };
        let (Ok(jid), Ok(origin)) = (std::str::from_utf8(jid), std::str::from_utf8(origin)) else {
            return 0;
        };
        i32::from(spl_client::keyed::check_relay_route(
            ca, jid, origin, bundle, now,
        ))
    })
    .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{Ipv6Addr, SocketAddrV4, SocketAddrV6};

    fn take_json(bytes: SplBytes) -> serde_json::Value {
        assert!(!bytes.ptr.is_null());
        assert!(bytes.len > 0);
        // SAFETY: `bytes` was returned by an `spl_*` entry point in this test.
        let slice = unsafe { slice::from_raw_parts(bytes.ptr, bytes.len) };
        let val: serde_json::Value = serde_json::from_slice(slice).expect("valid JSON");
        unsafe { spl_bytes_free(bytes) };
        val
    }

    #[test]
    fn spl_bytes_free_null_and_zero_len_are_safe_noops() {
        // SAFETY: null and zero-length buffers are explicitly documented no-ops.
        unsafe {
            spl_bytes_free(SplBytes {
                ptr: ptr::null_mut(),
                len: 0,
            });
            spl_bytes_free(SplBytes {
                ptr: ptr::null_mut(),
                len: 64,
            });
            let mut sentinel: u8 = 0xAA;
            spl_bytes_free(SplBytes {
                ptr: &raw mut sentinel,
                len: 0,
            });
            assert_eq!(sentinel, 0xAA);
        }
    }

    #[test]
    fn box_slice_zeroize_wipes_all_bytes_before_drop() {
        let mut boxed = b"SECRET_PRIVATE_KEY_MATERIAL_9876543210"
            .to_vec()
            .into_boxed_slice();
        zeroize_box_slice(&mut boxed);
        assert!(boxed.iter().all(|&b| b == 0));
        drop(boxed);

        // Also exercise the non-empty into_spl_bytes -> spl_bytes_free allocation round-trip.
        let payload = b"SECRET_ENVELOPE_BYTES_0123456789".to_vec();
        let bytes = into_spl_bytes(Zeroizing::new(payload.clone()));
        assert!(!bytes.ptr.is_null());
        assert_eq!(bytes.len, payload.len());
        // SAFETY: `bytes` was just returned by `into_spl_bytes` and is valid until freed.
        let view = unsafe { slice::from_raw_parts(bytes.ptr, bytes.len) };
        assert_eq!(view, payload.as_slice());
        // SAFETY: freeing the exact allocation returned by `into_spl_bytes` once.
        unsafe { spl_bytes_free(bytes) };
    }

    #[test]
    fn null_pointer_with_nonzero_len_fails_closed() {
        // SAFETY: null pointer with nonzero len is rejected before dereference.
        let val = take_json(unsafe { spl_derive_mark(ptr::null(), 16) });
        assert_eq!(val["ok"], false);
        assert_eq!(val["error"]["code"], "invalid_input");
    }

    #[test]
    fn catch_ffi_contains_panics_without_leaking_payload() {
        let val = take_json(catch_ffi(|| panic!("SECRET_PANIC_PAYLOAD_DO_NOT_LEAK")));
        assert_eq!(val["ok"], false);
        assert_eq!(val["error"]["code"], "internal_panic");
        assert!(!val.to_string().contains("SECRET_PANIC_PAYLOAD"));
    }

    #[test]
    fn darwin_nat64_ordering_preserves_loopback_prefers_nat64_drops_v4mapped_and_keeps_dns_order() {
        let lo_v4 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 21000));
        assert_eq!(order_resolved_addrs("127.0.0.1", vec![lo_v4]), vec![lo_v4]);

        let raw_v4 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(192, 0, 2, 10), 7657));
        let nat64 = SocketAddr::V6(SocketAddrV6::new(
            "64:ff9b::c000:020a".parse::<Ipv6Addr>().unwrap(),
            7657,
            0,
            0,
        ));
        assert_eq!(
            order_resolved_addrs("192.0.2.10", vec![raw_v4, nat64]),
            vec![nat64, raw_v4]
        );

        let v4_mapped = SocketAddr::V6(SocketAddrV6::new(
            "::ffff:192.0.2.10".parse::<Ipv6Addr>().unwrap(),
            7657,
            0,
            0,
        ));
        assert_eq!(
            order_resolved_addrs("192.0.2.10", vec![v4_mapped, raw_v4]),
            vec![raw_v4]
        );

        let dns_v4 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(198, 51, 100, 1), 443));
        let dns_v6 = SocketAddr::V6(SocketAddrV6::new(
            "2001:db8::1".parse::<Ipv6Addr>().unwrap(),
            443,
            0,
            0,
        ));
        assert_eq!(
            order_resolved_addrs("link.solstone.app", vec![dns_v4, dns_v6]),
            vec![dns_v4, dns_v6]
        );
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn darwin_resolver_converts_flowinfo_and_handles_ipv6_literals() {
        use spl_client::HostResolver;

        // SAFETY: `libc::sockaddr_in6` is a plain C struct; all-zero bytes are valid.
        let mut sin6: libc::sockaddr_in6 = unsafe { std::mem::zeroed() };
        sin6.sin6_family = libc::AF_INET6 as libc::sa_family_t;
        sin6.sin6_port = 7657u16.to_be();
        sin6.sin6_flowinfo = 0x0001_2345u32.to_be();
        sin6.sin6_scope_id = 3;
        sin6.sin6_addr.s6_addr = "fe80::1".parse::<Ipv6Addr>().unwrap().octets();
        let converted = darwin_resolver::socket_addr_from_in6(&sin6);
        assert_eq!(converted.port(), 7657);
        assert_eq!(converted.flowinfo(), 0x0001_2345);
        assert_eq!(converted.scope_id(), 3);

        let resolver = darwin_resolver::DarwinNat64Resolver;
        let doc_v6: IpAddr = "2001:db8::1".parse().unwrap();
        assert_eq!(
            resolver.resolve("2001:db8::1", 443).unwrap(),
            vec![SocketAddr::new(doc_v6, 443)]
        );
        assert_eq!(
            resolver.resolve("[2001:db8::1]", 443).unwrap(),
            vec![SocketAddr::new(doc_v6, 443)]
        );
        assert_eq!(
            resolver.resolve("[::1]", 8443).unwrap(),
            vec![SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), 8443)]
        );
        assert_eq!(
            resolver.resolve("localhost", 8443).unwrap(),
            vec![
                SocketAddr::from((Ipv4Addr::LOCALHOST, 8443)),
                SocketAddr::from((Ipv6Addr::LOCALHOST, 8443)),
            ]
        );
        let zoned = resolver.resolve("fe80::1%lo0", 7657).unwrap();
        assert_eq!(zoned.len(), 1);
        match zoned[0] {
            SocketAddr::V6(v6) => {
                assert_eq!(*v6.ip(), "fe80::1".parse::<Ipv6Addr>().unwrap());
                assert!(v6.scope_id() > 0);
            }
            SocketAddr::V4(v4) => panic!("expected IPv6 for zoned literal, got {v4}"),
        }
    }

    #[test]
    fn ffi_round_trip_helpers_work_and_reject_non_https_06() {
        let csr_req = br#"{"device_label":"unit-test-ios"}"#;
        // SAFETY: valid slice pointer and length.
        let csr_val = take_json(unsafe { spl_generate_csr(csr_req.as_ptr(), csr_req.len()) });
        assert_eq!(csr_val["ok"], true);
        assert!(
            csr_val["value"]["csr_pem"]
                .as_str()
                .unwrap()
                .contains("BEGIN CERTIFICATE REQUEST")
        );
        assert!(
            csr_val["value"]["key_pem"]
                .as_str()
                .unwrap()
                .contains("BEGIN PRIVATE KEY")
        );

        let mark_req = br#"{"jid":"4781a081-b68e-815b-87f4-979ab3970e9a"}"#;
        let mark_val = take_json(unsafe { spl_derive_mark(mark_req.as_ptr(), mark_req.len()) });
        assert_eq!(mark_val["ok"], true);
        assert_eq!(mark_val["value"]["words"].as_array().unwrap().len(), 2);

        // Non-HTTPS 06 custom relay origin must be rejected under strict_native.
        let bad_req = br#"{"link":"https://go.solstone.app/p#0R0820G60G40E4040C0M18283G4C50687G889GA8BCDE643A78E6A60E50F66E567E467A78F64E2E70B67E4E2E7216B6666E50","admission":"strict_native","normalize_zero_port":false}"#;
        let bad_val = take_json(unsafe { spl_parse_pair_link(bad_req.as_ptr(), bad_req.len()) });
        assert_eq!(bad_val["ok"], false);
        assert_eq!(bad_val["error"]["code"], "pair_link");
    }

    #[test]
    fn check_relay_route_and_comparison_reject_malformed_inputs() {
        let jid = b"f30ed159-ef46-8e9c-913f-e49f0fe7d201";
        let origin = b"https://relay.example";
        let bytes = [1u8; 4];
        // SAFETY: explicit null-pointer and valid-slice calls testing bounds rejection.
        unsafe {
            assert_eq!(
                solstone_check_relay_route(
                    ptr::null(),
                    0,
                    jid.as_ptr(),
                    jid.len(),
                    origin.as_ptr(),
                    origin.len(),
                    bytes.as_ptr(),
                    bytes.len(),
                    0,
                ),
                0
            );
            assert_eq!(
                solstone_check_relay_route(
                    bytes.as_ptr(),
                    bytes.len(),
                    jid.as_ptr(),
                    35,
                    origin.as_ptr(),
                    origin.len(),
                    bytes.as_ptr(),
                    bytes.len(),
                    0,
                ),
                0
            );
            assert_eq!(
                solstone_check_relay_route(
                    bytes.as_ptr(),
                    bytes.len(),
                    jid.as_ptr(),
                    jid.len(),
                    origin.as_ptr(),
                    origin.len(),
                    bytes.as_ptr(),
                    bytes.len(),
                    0,
                ),
                0
            );
        }

        // Truncated comparison payload returns invalid_input.
        let truncated = [0u8; 16];
        // SAFETY: valid slice pointer and length.
        let cmp_val = take_json(unsafe {
            enrollment::solstone_comparison(truncated.as_ptr(), truncated.len())
        });
        assert_eq!(cmp_val["ok"], false);
        assert_eq!(cmp_val["error"]["code"], "invalid_input");

        // Trailing byte on a packed comparison payload is rejected.
        let mut trailing = Vec::new();
        trailing.extend_from_slice(jid);
        trailing.extend_from_slice(&[0u8; 32]);
        for _ in 0..3 {
            trailing.extend_from_slice(&1u16.to_be_bytes());
            trailing.push(0x30);
        }
        trailing.push(0xff);
        // SAFETY: valid slice pointer and length.
        let trail_val = take_json(unsafe {
            enrollment::solstone_comparison(trailing.as_ptr(), trailing.len())
        });
        assert_eq!(trail_val["ok"], false);
        assert_eq!(trail_val["error"]["code"], "invalid_input");
    }

    #[test]
    fn wait_events_rejects_unknown_session_id() {
        let missing = take_json(spl_session_wait_events(999_999_997, 8, 5));
        assert_eq!(missing["ok"], false);
        assert_eq!(missing["error"]["code"], "not_found");
    }
}
