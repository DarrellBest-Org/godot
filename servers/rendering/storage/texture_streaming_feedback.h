/**************************************************************************/
/*  texture_streaming_feedback.h                                          */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#pragma once

#include "core/templates/local_vector.h"
#include "core/typedefs.h"

// Reads the image written by the streaming feedback pass, in which every pixel names one texture and how
// densely it is sampled there. Has no dependency on a rendering backend, so it can be unit tested on its own.
class TextureStreamingFeedback {
public:
	struct Pixel {
		uint32_t id = 0; // Material number << SLOT_BITS | slot in the material. 0 is a valid one.
		float uv_per_pixel = 0.0f; // 0 where nothing was reported. The shader never reports 0.
	};
	static_assert(sizeof(Pixel) == 8);

	static constexpr uint32_t SLOT_BITS = 5;
	static constexpr uint32_t SLOT_COUNT = 1 << SLOT_BITS;
	static constexpr uint32_t IGNORED_MATERIAL = 0xFFFF; // The draw call has 16 bits for the number.
	static constexpr uint32_t MAX_MATERIALS = IGNORED_MATERIAL;

	// For each material and slot, finds the length in screen pixels of one unit of UV where the texture appears
	// largest, or 0 if no pixel reported it. The result is indexed by Pixel::id. p_scale is the size of a feedback
	// pixel in screen pixels. Rounds up by at most a quarter of a mip.
	static void reduce(const Pixel *p_pixels, uint32_t p_pixel_count, uint32_t p_material_count, float p_scale, LocalVector<float> &r_pixels_per_uv);
};
