// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use solstone_import_transfer::{
    Answer, MAX_CHUNK, Window,
    mobile::{self, Id, Phone, Step},
    valid_receipt,
};
use std::time::Duration;

/// # Safety
/// The three NUL-separated protocol words are lent for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sol_import_proof(
    step: i32,
    http: i32,
    id: i32,
    data: *const u8,
    len: usize,
) -> i32 {
    if data.is_null() || !(2..=3074).contains(&len) {
        return -1;
    }
    // SAFETY: the caller lends len readable bytes until return.
    let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(data, len) }) else {
        return -1;
    };
    let mut words = text.split('\0');
    let (Some(status), Some(reason), Some(kind), None) =
        (words.next(), words.next(), words.next(), words.next())
    else {
        return -1;
    };
    let step = match step {
        0 => Step::Create,
        1 => Step::Save,
        2 => Step::Start,
        3 => Step::Inspect,
        _ => return -1,
    };
    let id = match id {
        0 => Id::Missing,
        1 => Id::Null,
        2 => Id::Other,
        3 => Id::Matching,
        4 => Id::Invalid,
        _ => return -1,
    };
    let Ok(http) = u16::try_from(http) else {
        return -1;
    };
    match mobile::proof(step, http, status, reason, kind, id) {
        Answer::Other => 0,
        Answer::Staged => 1,
        Answer::Started => 2,
        Answer::Duplicate => 3,
        Answer::Review => 4,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sol_import_open(
    http: i32,
    item: i32,
    upload: i32,
    total: i64,
    reported: i64,
    next: i64,
    chunk: i64,
    minimum: i64,
) -> i32 {
    let Ok(http) = u16::try_from(http) else {
        return -1;
    };
    if total <= 0 || reported <= 0 || next < 0 || chunk <= 0 || minimum < -1 {
        return 0;
    }
    mobile::open(
        http,
        (item == 1, upload == 1),
        total as u64,
        reported as u64,
        next as u64,
        chunk as u64,
        u64::try_from(minimum).ok(),
    ) as i32
}

#[unsafe(no_mangle)]
pub extern "C" fn sol_import_receipt(
    offset: i64,
    total: i64,
    sent: i64,
    next: i64,
    reported: i64,
    complete: i32,
) -> i32 {
    (offset >= 0
        && total > 0
        && sent > 0
        && next > 0
        && reported > 0
        && matches!(complete, 0 | 1)
        && valid_receipt(
            offset as u64,
            total as u64,
            sent as u64,
            next as u64,
            reported as u64,
            complete == 1,
        )) as i32
}

#[unsafe(no_mangle)]
pub extern "C" fn sol_import_length(size: i64, offset: i64, total: i64) -> i64 {
    if offset < 0 || total <= 0 {
        return -1;
    }
    Window {
        advertised: size as u64,
        limit: None,
    }
    .next_len(offset as u64, total as u64)
    .map_or(-1, |n| n as i64)
}

fn window(platform: i32, advertised: i64, current: i64) -> Option<(Phone, Window)> {
    let phone = match platform {
        1 => Phone::Ios,
        2 => Phone::Android,
        _ => return None,
    };
    if !(1..=MAX_CHUNK as i64).contains(&advertised) || current <= 0 {
        return None;
    }
    Some((
        phone,
        Window {
            advertised: advertised as u64,
            limit: Some(current as u64),
        },
    ))
}

#[unsafe(no_mangle)]
pub extern "C" fn sol_import_resume(
    platform: i32,
    advertised: i64,
    current: i64,
    previous: i64,
    offset: i64,
    total: i64,
    attempt: i64,
) -> i64 {
    let Some((phone, w)) = window(platform, advertised, current) else {
        return -1;
    };
    if previous < 0 || offset < 0 || total <= 0 || attempt < 0 {
        return -1;
    }
    phone
        .resume(
            w,
            previous as u64,
            offset as u64,
            total as u64,
            (attempt > 0).then_some(attempt as u64),
        )
        .map_or(-1, |n| n as i64)
}

#[repr(C)]
pub struct Growth {
    size: i64,
    streak: i32,
}
#[unsafe(no_mangle)]
pub extern "C" fn sol_import_grow(
    platform: i32,
    advertised: i64,
    current: i64,
    streak: i32,
    sent: i64,
    nanos: i64,
) -> Growth {
    let fail = Growth {
        size: -1,
        streak: 0,
    };
    let Some((phone, w)) = window(platform, advertised, current) else {
        return fail;
    };
    if sent <= 0 || nanos < 0 || !(0..=1).contains(&streak) {
        return fail;
    }
    let (size, fast) = phone.grow(
        w,
        streak as u8,
        sent as u64,
        Duration::from_nanos(nanos as u64),
    );
    Growth {
        size: size as i64,
        streak: fast.into(),
    }
}
