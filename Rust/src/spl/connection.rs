// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use super::ensure_apple_host_resolver;
use spl_client::keyed::{self, NativeProof, NativeSlot};
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use zeroize::Zeroizing;

type Check = extern "C" fn(*mut c_void) -> i32;
type Notify = extern "C" fn(*mut c_void);
type Read = extern "C" fn(*mut c_void, *mut u8, usize) -> usize;

#[repr(C)]
pub struct Callbacks {
    context: *mut c_void,
    current: Check,
    read: Read,
    admitted: Check,
    revoked: Notify,
    release: Notify,
}

// SAFETY: Swift transfers one retained, synchronized object. Its only
// accesses are these thread-safe callbacks, until the last Arc drops.
unsafe impl Send for Callbacks {}
// SAFETY: concurrent calls use the same serialized Swift guard.
unsafe impl Sync for Callbacks {}

impl Drop for Callbacks {
    fn drop(&mut self) {
        (self.release)(self.context);
    }
}

impl NativeSlot for Callbacks {
    fn current(&self) -> bool {
        (self.current)(self.context) == 1
    }

    fn proof(&self) -> Option<NativeProof> {
        let mut scratch = Zeroizing::new(vec![0u8; 65536]);
        let n = (self.read)(self.context, scratch.as_mut_ptr(), scratch.len());
        keyed::decode_proof_packed(scratch.get(..n)?)
    }

    fn admitted(&self) -> bool {
        (self.admitted)(self.context) == 1
    }

    fn revoked(&self) {
        (self.revoked)(self.context);
    }
}

/// # Safety
/// The context has a transferred retain, with non-null, thread-safe callbacks
/// valid until release. The read callback borrows its writable buffer for the
/// call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_keyed_connect(callbacks: Callbacks) -> u64 {
    catch_unwind(AssertUnwindSafe(move || {
        ensure_apple_host_resolver();
        keyed::connect_slot(Arc::new(callbacks))
    }))
    .ok()
    .flatten()
    .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Counters {
        current_calls: AtomicUsize,
        read_calls: AtomicUsize,
        release_calls: AtomicUsize,
    }

    extern "C" fn inactive_current(ctx: *mut c_void) -> i32 {
        // SAFETY: test passes a valid Arc<Counters> pointer from Arc::into_raw until release_counters.
        let c = unsafe { &*(ctx as *const Counters) };
        c.current_calls.fetch_add(1, Ordering::SeqCst);
        0
    }

    extern "C" fn never_read(ctx: *mut c_void, _: *mut u8, _: usize) -> usize {
        // SAFETY: test passes a valid Counters pointer until release.
        let c = unsafe { &*(ctx as *const Counters) };
        c.read_calls.fetch_add(1, Ordering::SeqCst);
        0
    }

    extern "C" fn never_admitted(_: *mut c_void) -> i32 {
        0
    }

    extern "C" fn noop_revoked(_: *mut c_void) {}

    extern "C" fn release_counters(ctx: *mut c_void) {
        // SAFETY: test retains Arc<Counters> via Arc::into_raw.
        let arc = unsafe { Arc::from_raw(ctx as *const Counters) };
        arc.release_calls.fetch_add(1, Ordering::SeqCst);
    }

    #[test]
    fn inactive_connect_returns_zero_and_releases_once() {
        let counters = Arc::new(Counters {
            current_calls: AtomicUsize::new(0),
            read_calls: AtomicUsize::new(0),
            release_calls: AtomicUsize::new(0),
        });
        let raw = Arc::into_raw(Arc::clone(&counters)) as *mut c_void;
        let callbacks = Callbacks {
            context: raw,
            current: inactive_current,
            read: never_read,
            admitted: never_admitted,
            revoked: noop_revoked,
            release: release_counters,
        };
        // SAFETY: raw owns one Arc reference released in release_counters.
        let sid = unsafe { solstone_keyed_connect(callbacks) };
        assert_eq!(sid, 0);
        assert_eq!(counters.current_calls.load(Ordering::SeqCst), 1);
        assert_eq!(counters.read_calls.load(Ordering::SeqCst), 0);
        assert_eq!(counters.release_calls.load(Ordering::SeqCst), 1);
    }

    extern "C" fn copy_vec(ctx: *mut c_void, out: *mut u8, cap: usize) -> usize {
        // SAFETY: test passes a valid Box<Vec<u8>> freed in release_vec; out has cap writable bytes.
        let data = unsafe { &*(ctx as *const Vec<u8>) };
        let n = data.len().min(cap);
        // SAFETY: non-overlapping slices within bounds.
        unsafe { std::ptr::copy_nonoverlapping(data.as_ptr(), out, n) };
        data.len()
    }

    extern "C" fn release_vec(ctx: *mut c_void) {
        // SAFETY: test passes a Box<Vec<u8>> via Box::into_raw.
        unsafe { drop(Box::from_raw(ctx as *mut Vec<u8>)) };
    }

    extern "C" fn active_current(_: *mut c_void) -> i32 {
        1
    }

    fn callbacks_for(payload: Vec<u8>) -> Callbacks {
        Callbacks {
            context: Box::into_raw(Box::new(payload)) as *mut c_void,
            current: active_current,
            read: copy_vec,
            admitted: never_admitted,
            revoked: noop_revoked,
            release: release_vec,
        }
    }

    #[test]
    fn callbacks_proof_delegates_direct_and_relay() {
        use spl_client::keyed::NativeRoute;
        use std::net::Ipv4Addr;

        let mut direct = [vec![3; 16], vec![7; 32]].concat();
        direct.extend(3000u16.to_be_bytes());
        direct.extend(b"10.0.0.2,10.0.0.1");
        let parsed = callbacks_for(direct.clone()).proof().unwrap();
        assert_eq!(parsed.id, [3; 16]);
        assert_eq!(*parsed.device, [7; 32]);
        match parsed.route {
            NativeRoute::Direct(ips, port) => {
                assert_eq!(
                    ips,
                    vec![Ipv4Addr::new(10, 0, 0, 2), Ipv4Addr::new(10, 0, 0, 1)]
                );
                assert_eq!(port, 3000);
            }
            NativeRoute::Relay { .. } => panic!("expected direct route"),
        }

        direct.push(b',');
        assert!(callbacks_for(direct).proof().is_none());

        let jid = b"00000000-0000-4000-8000-000000000001";
        let origin = b"https://link.solstone.app";
        let mut relay = [vec![4; 16], vec![8; 32]].concat();
        relay.extend(0u16.to_be_bytes());
        relay.extend_from_slice(jid);
        relay.extend((origin.len() as u16).to_be_bytes());
        relay.extend_from_slice(origin);
        relay.extend_from_slice(&[2, 9, 9]);
        let parsed_relay = callbacks_for(relay).proof().unwrap();
        match parsed_relay.route {
            NativeRoute::Relay {
                origin: parsed_origin,
                jid: parsed_jid,
                bundle,
            } => {
                assert_eq!(parsed_origin, "https://link.solstone.app");
                assert_eq!(parsed_jid, "00000000-0000-4000-8000-000000000001");
                assert_eq!(&*bundle, &[2, 9, 9]);
            }
            NativeRoute::Direct(..) => panic!("expected relay route"),
        }
    }
}
