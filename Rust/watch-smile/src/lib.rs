// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

//! Static library wrapper linking upstream MIT `smile` (SMILe) for watchOS.
//! Keeps all 12 C ABI entry points declared in `include/smile.h` referenced so
//! the static archive exports every symbol required by `SolstoneSmile`.

extern crate smile;

use core::ffi::{c_char, c_void};

// SAFETY: Declarations match `include/smile.h` and upstream `smile::bridge`
// (`solpbc/SMILe` rev `03a8aedd57b6953a02affa22576a1314f4d5ed50`) verbatim.
// Referencing all 12 symbols in a `#[used]` table forces the linker to retain
// them inside `libsolstone_watch_smile.a` without duplicating FFI wrappers.
unsafe extern "C" {
    fn smile_open(xml: *const u8, length: u32) -> *mut c_void;
    fn smile_open_with(xml: *const u8, length: u32, mode: i32, rgb: u32) -> *mut c_void;
    fn smile_info(handle: *const c_void, field: u32, size: *mut u32) -> *const u8;
    fn smile_error(handle: *const c_void) -> *const c_char;
    fn smile_close(handle: *mut c_void);
    fn smile_reset(handle: *mut c_void);
    fn smile_span(handle: *const c_void, index: i32, size: *mut u32) -> *const f32;
    fn smile_text(handle: *const c_void, index: u32, size: *mut u32) -> *const u8;
    fn smile_set_text(handle: *mut c_void, id: *const c_char, text: *const u8, size: u32) -> i32;
    fn smile_pixels(handle: *const c_void, index: u32, size: *mut u32) -> *const u8;
    fn smile_queue(handle: *mut c_void, at: i64, id: *const c_char, kind: i32, value: f32) -> i32;
    fn smile_draw(handle: *mut c_void, ms: i64, width: f32, height: f32) -> i64;
}

#[repr(transparent)]
struct ExportedSymbol(*const ());

// SAFETY: `ExportedSymbol` holds immutable C ABI function pointers solely to
// retain all 12 `smile_*` symbols in `libsolstone_watch_smile.a`.
unsafe impl Sync for ExportedSymbol {}

#[used]
static SMILE_FFI_EXPORTS: [ExportedSymbol; 12] = [
    ExportedSymbol(smile_open as *const ()),
    ExportedSymbol(smile_open_with as *const ()),
    ExportedSymbol(smile_info as *const ()),
    ExportedSymbol(smile_error as *const ()),
    ExportedSymbol(smile_close as *const ()),
    ExportedSymbol(smile_reset as *const ()),
    ExportedSymbol(smile_span as *const ()),
    ExportedSymbol(smile_text as *const ()),
    ExportedSymbol(smile_set_text as *const ()),
    ExportedSymbol(smile_pixels as *const ()),
    ExportedSymbol(smile_queue as *const ()),
    ExportedSymbol(smile_draw as *const ()),
];

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};

    #[test]
    fn smile_c_abi_roundtrip() {
        let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 200"><circle id="c" cx="100" cy="100" r="10" fill="#ffffff"/><text id="t" x="100" y="100" font-size="12" fill="#ffffff">hi</text></svg>"##;
        // SAFETY: Valid UTF-8 SVG buffer and valid C strings; handle is always
        // closed before returning.
        unsafe {
            assert_eq!(SMILE_FFI_EXPORTS.len(), 12);
            assert!(SMILE_FFI_EXPORTS.iter().all(|entry| !entry.0.is_null()));
            let h = smile_open_with(svg.as_ptr(), svg.len() as u32, 0, 0);
            assert!(!h.is_null());
            let err = CStr::from_ptr(smile_error(h)).to_str().unwrap();
            assert!(err.is_empty(), "unexpected smile_error: {err}");

            let mut info_len = 0u32;
            let _ = smile_info(h, 0, &mut info_len);

            let mut span_len = 0u32;
            let rows = smile_span(h, -1, &mut span_len);
            assert!(!rows.is_null() && span_len >= 24);

            let label_id = CString::new("t").unwrap();
            let next = b"calm";
            let row_idx = smile_set_text(h, label_id.as_ptr(), next.as_ptr(), next.len() as u32);
            assert!(row_idx >= 0);

            let mut text_len = 0u32;
            let txt_ptr = smile_text(h, row_idx as u32, &mut text_len);
            assert!(!txt_ptr.is_null());
            assert_eq!(std::slice::from_raw_parts(txt_ptr, text_len as usize), next);

            let mut px_len = 0u32;
            assert!(smile_pixels(h, 0, &mut px_len).is_null());

            let circle_id = CString::new("c").unwrap();
            assert_eq!(smile_queue(h, 0, circle_id.as_ptr(), 12, 24.0), 0);
            assert!(smile_draw(h, 16, 200.0, 200.0) >= -1);
            smile_reset(h);
            smile_close(h);
        }
    }
}
