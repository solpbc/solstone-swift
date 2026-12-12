// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

mod download;
#[path = "../../vendor/solstone-folder-eligibility/ffi/folder.rs"]
mod folder;
mod import;

use solstone_core_structured_exports::{MAX_STRUCTURED_EXPORT_BYTES, recognize_mobile};
use std::sync::Mutex;

/// Returns 0 for no match, 1 for transcript, 2 for unreadable, -1 for a fault.
///
/// # Safety
/// For nonzero lengths the caller lends a readable, immutable buffer of
/// exactly `len` bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_recognize(format: i32, data: *const u8, len: usize) -> i32 {
    if len == 0 {
        return recognize_mobile(format, &[]);
    }
    if data.is_null() || len > MAX_STRUCTURED_EXPORT_BYTES {
        return -1;
    }
    // SAFETY: the caller keeps the bounded slice alive until we return.
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    static PARSER: Mutex<()> = Mutex::new(());
    let _guard = PARSER.lock().unwrap_or_else(|e| e.into_inner());
    std::panic::catch_unwind(|| recognize_mobile(format, bytes)).unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_buffers_are_faults() {
        // SAFETY: null parameters are rejected before any access.
        unsafe {
            assert_eq!(solstone_recognize(3, std::ptr::null(), 1), -1);
            assert_eq!(solstone_recognize(3, std::ptr::null(), 0), 0);
            assert_eq!(solstone_recognize(0, std::ptr::null(), 0), -1);
        }
    }
}
