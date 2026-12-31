// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use crate::notice::{SolstoneNoticeBytes, into_ffi_bytes};
use serde_json::{Value, json};
use solstone_core_garmin_glow::{HEADER, Kind, Message, Problem, Took, leave, receive, standing};
use solstone_core_ogg_opus::prepare_rest;
use std::{panic::catch_unwind, path::Path, slice};

const LONGEST_PATH: usize = 4_096;
const LONGEST_MESSAGE: usize = 65_536;
const LARGEST_CLIP: usize = 64 << 20;

/// # Safety
/// For a nonzero `len` the caller lends `len` readable bytes at `data` for as long as `'a`.
unsafe fn lent<'a>(data: *const u8, len: usize, most: usize) -> Option<&'a [u8]> {
    if data.is_null() || !(1..=most).contains(&len) {
        return None;
    }
    // SAFETY: not null, bounded, and the caller keeps it readable.
    Some(unsafe { slice::from_raw_parts(data, len) })
}

/// Empty when there is nothing to say, and also when something here gave up.
fn answer(work: impl FnOnce() -> Option<Value> + std::panic::UnwindSafe) -> SolstoneNoticeBytes {
    let value = catch_unwind(work).ok().flatten();
    into_ffi_bytes(value.map_or_else(Vec::new, |value| value.to_string().into_bytes()))
}

fn root(bytes: &[u8]) -> Option<&Path> {
    let path = Path::new(std::str::from_utf8(bytes).ok()?);
    path.is_absolute().then_some(path)
}

fn told(problems: Vec<Problem>) -> Value {
    problems
        .into_iter()
        .map(|problem| json!({"at": problem.at, "error": problem.error}))
        .collect()
}

/// Keeps one message, and says what it was and what it brought. Empty when it isn't ours to answer.
///
/// # Safety
/// `path` and `message` lend `path_len` and `len` readable bytes for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_garmin_glow_receive(
    path: *const u8,
    path_len: usize,
    message: *const u8,
    len: usize,
    now: i64,
) -> SolstoneNoticeBytes {
    // SAFETY: the caller lends both until we return.
    let (path, raw) = unsafe {
        (
            lent(path, path_len, LONGEST_PATH),
            lent(message, len, LONGEST_MESSAGE),
        )
    };
    answer(|| {
        let message = Message::parse(raw?)?;
        let (took, problems) = receive(root(path?)?, &message, now);
        Some(json!({
            "kind": match message.kind {
                Kind::Voice => "voice",
                Kind::Note => "note",
                Kind::End => "end",
                Kind::Hello => "hello",
                Kind::Words => "words",
            },
            "reply": message.reply_wanted,
            "background": message.background,
            "part": message.part,
            "item": message.item,
            "took": match took {
                Took::Nothing => "nothing",
                Took::Item => "item",
                Took::Glow => "glow",
            },
            "problems": told(problems),
        }))
    })
}

/// Where the item of a message stands. The message's first 82 bytes are enough.
///
/// # Safety
/// As for [`solstone_garmin_glow_receive`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_garmin_glow_standing(
    path: *const u8,
    path_len: usize,
    message: *const u8,
    len: usize,
) -> SolstoneNoticeBytes {
    // SAFETY: the caller lends both until we return.
    let (path, raw) = unsafe {
        (
            lent(path, path_len, LONGEST_PATH),
            lent(message, len, LONGEST_MESSAGE),
        )
    };
    answer(|| {
        let raw = raw?;
        let message = Message::parse(raw.get(..HEADER)?)?;
        let standing = standing(root(path?)?, &message);
        Some(json!({"item": standing.item, "next": standing.next, "done": standing.done}))
    })
}

/// Finishes what was stopped halfway, and makes a glow of every window that is ready.
///
/// # Safety
/// `path` lends `path_len` readable bytes for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_garmin_glow_leave(
    path: *const u8,
    path_len: usize,
    now: i64,
) -> SolstoneNoticeBytes {
    // SAFETY: the caller lends it until we return.
    let path = unsafe { lent(path, path_len, LONGEST_PATH) };
    answer(|| Some(json!({"problems": told(leave(root(path?)?, now))})))
}

fn rest(clip: &[u8]) -> Vec<u8> {
    let Some(sound) = prepare_rest(clip) else {
        return vec![0];
    };
    [
        &[1 + u8::from(sound.damaged)][..],
        &sound.skipped.to_be_bytes(),
        &sound.samples.to_be_bytes(),
        &sound.bytes,
    ]
    .concat()
}

/// Makes the end of a recorded clip playable when its start went to another phone. The answer is one
/// byte, 0 when no sound is left and 2 when whole pages had to be left out, or else 1. After 1 or 2
/// come how much of the clip was before it and how long it is, both as 8 big-endian bytes in samples
/// at 48 kHz, and then the sound. Empty when something here gave up.
///
/// # Safety
/// `clip` lends `len` readable bytes for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn solstone_garmin_rest(clip: *const u8, len: usize) -> SolstoneNoticeBytes {
    // SAFETY: the caller lends it until we return.
    let clip = unsafe { lent(clip, len, LARGEST_CLIP) };
    let rest = catch_unwind(|| Some(rest(clip?))).ok().flatten();
    into_ffi_bytes(rest.unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::notice::solstone_notice_free_bytes;
    use solstone_core_garmin_glow::tag;

    fn read(bytes: SolstoneNoticeBytes) -> Option<Value> {
        if bytes.ptr.is_null() {
            return None;
        }
        // SAFETY: the bridge returned these bytes, and they are freed once.
        unsafe {
            let value = serde_json::from_slice(slice::from_raw_parts(bytes.ptr, bytes.len));
            solstone_notice_free_bytes(bytes);
            Some(value.unwrap())
        }
    }

    fn call(path: &str, raw: &[u8]) -> (Option<Value>, Option<Value>) {
        // SAFETY: both slices outlive the calls.
        unsafe {
            let (path, len) = (path.as_ptr(), path.len());
            (
                read(solstone_garmin_glow_receive(
                    path,
                    len,
                    raw.as_ptr(),
                    raw.len(),
                    1,
                )),
                read(solstone_garmin_glow_standing(
                    path,
                    len,
                    raw.as_ptr(),
                    raw.len(),
                )),
            )
        }
    }

    fn message(kind: u8, payload: &[u8]) -> Vec<u8> {
        let mut raw = b"SLG1\x01\x04".to_vec();
        raw.extend([kind, 0]);
        for id in 1..=3 {
            let mut id = [id; 16];
            id[6] = 0x40;
            id[8] = 0x80;
            raw.extend(id);
        }
        raw.extend(1_798_000_000_000_i64.to_be_bytes());
        raw.extend(0_i16.to_be_bytes());
        raw.extend([0, 0, 0, 1]);
        raw.extend([0; 8]);
        raw.extend((payload.len() as u16).to_be_bytes());
        raw.extend(tag(payload).to_be_bytes());
        raw.extend(payload);
        raw
    }

    #[test]
    fn a_note_is_kept_and_told_of() {
        let folder = std::env::temp_dir().join(format!("garmin-glow-{}", std::process::id()));
        std::fs::create_dir(&folder).unwrap();
        let path = folder.to_str().unwrap();
        let note = br#"{"text":"i feel calm","category":"feel","parts":["feel","calm"]}"#;
        let raw = message(2, note);
        let (heard, standing) = call(path, &raw);
        let heard = heard.unwrap();
        assert_eq!(heard["kind"], "note");
        assert_eq!(heard["took"], "item");
        assert_eq!(heard["reply"], true);
        assert_eq!(heard["problems"], json!([]));
        let standing = standing.unwrap();
        assert_eq!(standing["item"], heard["item"]);
        assert_eq!(
            (&standing["next"], &standing["done"]),
            (&json!(1), &json!(true))
        );
        // SAFETY: the path outlives the call.
        let left = read(unsafe { solstone_garmin_glow_leave(path.as_ptr(), path.len(), 1) });
        assert_eq!(left.unwrap()["problems"], json!([]));
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn what_is_not_ours_gets_nothing() {
        let hello = message(4, b"");
        assert_eq!(call("/nowhere", &hello).0.unwrap()["kind"], "hello");
        for raw in [&hello[..81], b"SLV3", b""] {
            assert_eq!(call("/nowhere", raw), (None, None));
        }
        for path in ["", "here"] {
            assert_eq!(call(path, &hello), (None, None));
        }
        // SAFETY: null is refused before any access.
        unsafe {
            assert!(read(solstone_garmin_glow_leave(std::ptr::null(), 4, 1)).is_none());
        }
    }
}
