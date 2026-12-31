// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#pragma once
#include "notice.h"

// A Garmin watch's glow messages. `path` is the folder they are kept in, absolute, as UTF-8, and
// `now` is in milliseconds since 1970. These calls write to that folder and wait for the disk, so
// make them away from the main thread. The answer is JSON, and empty when there is none.
// Release it with solstone_notice_free_bytes.
SolstoneNoticeBytes solstone_garmin_glow_receive(const uint8_t *path, size_t path_len,
                                                 const uint8_t *message, size_t len, int64_t now);
SolstoneNoticeBytes solstone_garmin_glow_standing(const uint8_t *path, size_t path_len,
                                                  const uint8_t *message, size_t len);
SolstoneNoticeBytes solstone_garmin_glow_leave(const uint8_t *path, size_t path_len, int64_t now);

// Makes the end of a recorded clip playable without its start. The answer's layout is in
// src/garmin.rs, and it is empty when this gave up. Release it with solstone_notice_free_bytes.
SolstoneNoticeBytes solstone_garmin_rest(const uint8_t *clip, size_t len);
