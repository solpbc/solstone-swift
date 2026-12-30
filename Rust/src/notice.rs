// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use std::panic::catch_unwind;
use std::ptr::{self, slice_from_raw_parts_mut};

use solstone_notice_presentation::ffi_json::dispatch_json;

#[repr(C)]
pub struct SolstoneNoticeBytes {
    pub ptr: *mut u8,
    pub len: usize,
}

pub(crate) fn into_ffi_bytes(bytes: Vec<u8>) -> SolstoneNoticeBytes {
    if bytes.is_empty() {
        return SolstoneNoticeBytes {
            ptr: ptr::null_mut(),
            len: 0,
        };
    }
    let boxed = bytes.into_boxed_slice();
    let len = boxed.len();
    let ptr = Box::into_raw(boxed) as *mut u8;
    SolstoneNoticeBytes { ptr, len }
}

/// Dispatches one tagged UTF-8 JSON request into `solstone_notice_presentation::ffi_json`.
///
/// The returned buffer is owned by the caller and must be freed via
/// [`solstone_notice_free_bytes`]. Never panics across the C ABI boundary.
///
/// # Safety
/// When `len > 0` and `input` is non-null, `input` must point to `len` readable bytes
/// valid for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_notice_dispatch_json(
    input: *const u8,
    len: usize,
) -> SolstoneNoticeBytes {
    if input.is_null() && len > 0 {
        return into_ffi_bytes(br#"{"ok":false,"error":"null input"}"#.to_vec());
    }
    let slice: &[u8] = if len == 0 {
        &[]
    } else {
        // SAFETY: caller guarantees `input` is non-null and valid for `len` bytes.
        unsafe { std::slice::from_raw_parts(input, len) }
    };
    let output = catch_unwind(|| dispatch_json(slice))
        .unwrap_or_else(|_| br#"{"ok":false,"error":"internal panic"}"#.to_vec());
    into_ffi_bytes(output)
}

/// Releases a buffer returned by [`solstone_notice_dispatch_json`].
///
/// Safe no-op when `bytes.ptr` is null or `bytes.len == 0`.
///
/// # Safety
/// `bytes` must be a buffer previously returned by [`solstone_notice_dispatch_json`]
/// (and not already freed), or have `ptr == null` / `len == 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_notice_free_bytes(bytes: SolstoneNoticeBytes) {
    if bytes.ptr.is_null() || bytes.len == 0 {
        return;
    }
    // SAFETY: `bytes.ptr` and `bytes.len` came from `Box::into_raw(vec.into_boxed_slice())`.
    unsafe {
        drop(Box::from_raw(slice_from_raw_parts_mut(
            bytes.ptr, bytes.len,
        )));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call_str(input: &[u8]) -> String {
        // SAFETY: `input` is a valid Rust byte slice for the duration of the call.
        let raw = unsafe { solstone_notice_dispatch_json(input.as_ptr(), input.len()) };
        assert!(!raw.ptr.is_null());
        assert!(raw.len > 0);
        // SAFETY: `raw` points to `raw.len` initialized UTF-8 bytes returned by `dispatch_json`.
        let slice = unsafe { std::slice::from_raw_parts(raw.ptr, raw.len) };
        let text = std::str::from_utf8(slice).expect("valid utf-8").to_owned();
        // SAFETY: `raw` was returned by `solstone_notice_dispatch_json` and is freed once.
        unsafe { solstone_notice_free_bytes(raw) };
        text
    }

    fn bool_json(token: &str) -> &'static str {
        match token {
            "0" => "false",
            "1" => "true",
            other => panic!("bad flag {other}"),
        }
    }

    fn disposition_json(token: &str) -> String {
        match token {
            "none" => "null".to_owned(),
            other => format!("\"{other}\""),
        }
    }

    #[test]
    fn dispatch_matches_all_presentation_vectors() {
        let text =
            include_str!("../../vendor/solstone-notice-presentation/vectors/presentation.tsv");
        let mut rows = 0;
        let mut saw_header = false;
        for raw in text.lines() {
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let f: Vec<&str> = line.split_whitespace().collect();
            if !saw_header {
                saw_header = true;
                continue;
            }
            assert_eq!(f.len(), 17, "{}", f[0]);
            let req = format!(
                r#"{{"op":"decide","fact":{{"scope_changed":{},"same_scope":{},"revision":"{}","arrival":"{}","disposition":{},"alert":{},"read":{},"explicit_unread":{},"settled":{},"outstanding":{},"permission":{},"preference":{},"foreground":{}}}}}"#,
                bool_json(f[1]),
                bool_json(f[2]),
                f[3],
                f[4],
                disposition_json(f[5]),
                bool_json(f[6]),
                bool_json(f[7]),
                bool_json(f[8]),
                bool_json(f[9]),
                bool_json(f[10]),
                bool_json(f[11]),
                bool_json(f[12]),
                bool_json(f[13]),
            );
            let expected = format!(
                r#"{{"ok":true,"result":{{"accept":{},"effect":"{}","remember":{}}}}}"#,
                bool_json(f[15]),
                f[14],
                bool_json(f[16]),
            );
            assert_eq!(call_str(req.as_bytes()), expected, "{}", f[0]);
            rows += 1;
        }
        assert!(saw_header);
        assert_eq!(rows, 44);
    }

    #[test]
    fn dispatch_handles_null_invalid_and_free_safely() {
        // SAFETY: null/zero-length buffers are explicitly guarded.
        unsafe {
            let null_nonzero = solstone_notice_dispatch_json(ptr::null(), 5);
            let slice = std::slice::from_raw_parts(null_nonzero.ptr, null_nonzero.len);
            assert!(std::str::from_utf8(slice).unwrap().contains("\"ok\":false"));
            solstone_notice_free_bytes(null_nonzero);

            let null_zero = solstone_notice_dispatch_json(ptr::null(), 0);
            let slice = std::slice::from_raw_parts(null_zero.ptr, null_zero.len);
            assert!(std::str::from_utf8(slice).unwrap().contains("\"ok\":false"));
            solstone_notice_free_bytes(null_zero);

            solstone_notice_free_bytes(SolstoneNoticeBytes {
                ptr: ptr::null_mut(),
                len: 0,
            });
            solstone_notice_free_bytes(SolstoneNoticeBytes {
                ptr: ptr::null_mut(),
                len: 16,
            });
        }

        for bad in [&[0xffu8, 0xfe][..], b"{not json", br#"{"op":"unknown"}"#] {
            let resp = call_str(bad);
            assert!(resp.contains("\"ok\":false"), "{resp}");
        }
    }

    #[test]
    fn dispatch_round_trips_book_step() {
        let req = br#"{"op":"book_step","book":null,"command":{"cmd":"apply_pairing_change","new_scope":"0000000000000007"}}"#;
        let resp = call_str(req);
        assert!(resp.contains("\"ok\":true"), "{resp}");
        assert!(
            resp.contains("\"pairing_scope\":\"0000000000000007\""),
            "{resp}"
        );
        assert!(resp.contains("\"dirty\":true"), "{resp}");
    }
}
