// SPDX-License-Identifier: MIT
// Copyright (c) 2026 sol pbc
#pragma once
#include <stdint.h>
typedef struct Smile Smile;
// One owner. Release a failed load too. All borrowed spans expire on release.
// Read the frame before the next operation. Size is in floats.
Smile* smile_open(const uint8_t* xml, uint32_t length);
enum SmileMode { SMILE_STRICT, SMILE_LOOSE };
Smile* smile_open_with(const uint8_t* xml, uint32_t length, int32_t mode,
                       uint32_t rgb);
enum SmileField { SMILE_TITLE, SMILE_DESCRIPTION, SMILE_WARNINGS };
// Borrowed UTF-8. Empty fields return NULL with size zero.
const uint8_t* smile_info(const Smile*, uint32_t field, uint32_t* size);
const char* smile_error(const Smile*);
void smile_close(Smile*);
void smile_reset(Smile*);
const float* smile_span(const Smile*, int32_t index, uint32_t* size);
// Borrowed UTF-8, size in bytes.
const uint8_t* smile_text(const Smile*, uint32_t index, uint32_t* size);
// Replace a label immediately. Returns its row or -2. Read text again after edits.
int32_t smile_set_text(Smile*, const char* id, const uint8_t* text, uint32_t size);
// Premultiplied sRGB RGBA for a layer. Size in bytes.
const uint8_t* smile_pixels(const Smile*, uint32_t index, uint32_t* size);
enum SmileProperty {
  SMILE_BEGIN,
  SMILE_ROTATE,
  SMILE_FILL_OPACITY,
  SMILE_STROKE_OPACITY,
  SMILE_SCALE,
  SMILE_TRANSLATE_X,
  SMILE_TRANSLATE_Y,
  SMILE_OPACITY,
  SMILE_FILL,
  SMILE_STROKE,
  SMILE_X,
  SMILE_Y,
  SMILE_RADIUS,
  SMILE_WIDTH,
  SMILE_HEIGHT,
  SMILE_STROKE_WIDTH,
  SMILE_END,
  SMILE_SCALE_LOCAL
};
// Queue one SmileProperty. Zero means success.
int32_t smile_queue(Smile*, int64_t at, const char* id, int32_t kind,
                    float value);
// -2 error, -1 continuous, 0 idle, positive next change in document ms.
int64_t smile_draw(Smile*, int64_t ms, float width, float height);
