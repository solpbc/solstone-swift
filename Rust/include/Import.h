// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc
#pragma once
#include <stddef.h>
#include <stdint.h>

// Negative means bridge failure. Only an explicit positive decision permits progress.
int32_t sol_import_proof(int32_t step, int32_t http, int32_t id, const uint8_t *words, size_t len);
int32_t sol_import_open(int32_t http, int32_t item, int32_t upload, int64_t total, int64_t reported, int64_t next, int64_t chunk, int64_t minimum);
int32_t sol_import_receipt(int64_t offset, int64_t total, int64_t sent, int64_t next, int64_t reported, int32_t complete);
int64_t sol_import_length(int64_t size, int64_t offset, int64_t total);
int64_t sol_import_resume(int32_t platform, int64_t advertised, int64_t current, int64_t previous, int64_t offset, int64_t total, int64_t attempt);
typedef struct { int64_t size; int32_t streak; } SolImportGrowth;
SolImportGrowth sol_import_grow(int32_t platform, int64_t advertised, int64_t current, int32_t streak, int64_t sent, int64_t nanos);
