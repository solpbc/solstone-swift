// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use solstone_core_structured_exports::{MAX_STRUCTURED_EXPORT_BYTES, Recognition, recognize};
use std::sync::Mutex;

// A small JSON document can expand into millions of heap allocations. Bound
// the tree before building it. Ignore punctuation inside strings. Treat a
// budget refusal like unreadable input, never as permission to send a document.
fn within_mobile_budget(json: &[u8]) -> bool {
    let mut budget: i64 = 128 * 1024 * 1024;
    let mut quoted = false;
    let mut escape = false;
    for &byte in json {
        if escape {
            escape = false;
        } else if byte == b'"' {
            quoted = !quoted;
        } else if quoted {
            escape = byte == b'\\';
        } else {
            // Approximate container, array slot and map entry costs. This
            // bounds structural density independently of the input byte cap.
            budget -= match byte {
                b'{' => 640,
                b'[' | b',' | b':' => 64,
                _ => continue,
            };
            if budget < 0 {
                return false;
            }
        }
    }
    true
}

/// Returns 0 for no match, 1 for transcript, 2 for unreadable, -1 for a fault.
///
/// # Safety
/// For nonzero lengths the caller lends a readable, immutable buffer of
/// exactly `len` bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_recognize(format: i32, data: *const u8, len: usize) -> i32 {
    let ext = match format {
        1 => "json",
        2 => "csv",
        3 => "tsv",
        4 => "html",
        _ => return -1,
    };
    if len == 0 {
        return 0;
    }
    if data.is_null() || len > MAX_STRUCTURED_EXPORT_BYTES {
        return -1;
    }
    // SAFETY: the caller keeps the bounded slice alive until we return.
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    static PARSER: Mutex<()> = Mutex::new(());
    let _guard = PARSER.lock().unwrap_or_else(|e| e.into_inner());
    std::panic::catch_unwind(|| {
        if format == 1 && !within_mobile_budget(bytes) {
            return 2;
        }
        match recognize(ext, bytes) {
            Recognition::NoMatch => 0,
            Recognition::Transcript => 1,
            Recognition::Unreadable => 2,
        }
    })
    .unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dense_json_and_quoted_punctuation() {
        assert!(!within_mobile_budget(b"0,".repeat(2_200_000).as_slice()));
        let text = format!(r#"["\"{}"]"#, "{".repeat(250_000));
        assert!(within_mobile_budget(text.as_bytes()));
    }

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
