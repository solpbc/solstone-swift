// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#pragma once
#include <stdbool.h>
#include <stdint.h>

// Integer codes only. No notice text and no credential crosses this bridge.
// revision: 0 absent, 1 older, 2 same, 3 newer
// arrival: 0 live, 1 catch-up, 2 repeat, 3 sealed
// disposition: 0 none, 1 event, 2 active, 3 resolved, 4 withdrawn
// effect: 0 ignore, 1 reset, 2 clear, 3 inline, 4 local, 5 sealed
typedef struct {
    bool scope_changed;
    bool same_scope;
    int32_t revision;
    int32_t arrival;
    int32_t disposition;
    bool alert;
    bool read;
    bool explicit_unread;
    bool settled;
    bool outstanding;
    bool permission;
    bool preference;
    bool foreground;
} SolstoneNoticeFact;

typedef struct {
    int32_t effect;
    bool accept;
    bool remember;
} SolstoneNoticeDecision;

SolstoneNoticeDecision solstone_notice_decide(SolstoneNoticeFact fact);
