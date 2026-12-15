// SPDX-License-Identifier: AGPL-3.0-only
#pragma once
#include "download.h"
#include "Import.h"
#include "folder.h"
#include "notice.h"
#include "spl_client_ffi.h"
#include <stddef.h>
#include <stdint.h>

// Borrowed input. JSON 1, CSV 2, TSV 3, HTML 4.
// No match 0, transcript 1, unreadable 2, bridge error -1.
int32_t solstone_recognize(int32_t format, const uint8_t *data, size_t len);
