// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#pragma once
#include <stddef.h>
#include <stdint.h>

// Tagged UTF-8 JSON dispatch over the shared notice presentation engine.
// Every non-empty returned buffer must be released with solstone_notice_free_bytes.
typedef struct {
    uint8_t *ptr;
    size_t len;
} SolstoneNoticeBytes;

SolstoneNoticeBytes solstone_notice_dispatch_json(const uint8_t *input, size_t len);
void solstone_notice_free_bytes(SolstoneNoticeBytes bytes);
