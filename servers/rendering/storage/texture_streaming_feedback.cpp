/**************************************************************************/
/*  texture_streaming_feedback.cpp                                        */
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

#include "texture_streaming_feedback.h"

#include "core/math/math_funcs.h"

// Quarters of a mip, from 1 to 2^16 pixels per unit of UV.
static constexpr uint32_t BINS_PER_MIP = 4;
static constexpr uint32_t BIN_COUNT = 64;

// Derivatives go wrong where triangles meet, for example along a mirrored seam. Such pixels are few and isolated,
// so on surfaces that are large enough to have some, the finest ones don't count.
static constexpr uint32_t PIXELS_PER_OUTLIER = 64;
static constexpr uint32_t MAX_OUTLIERS = 2;

void TextureStreamingFeedback::reduce(const Pixel *p_pixels, uint32_t p_pixel_count, uint32_t p_material_count, float p_scale, LocalVector<float> &r_pixels_per_uv) {
	const uint32_t id_count = p_material_count * SLOT_COUNT;

	LocalVector<uint16_t> histograms; // BIN_COUNT for each id that has pixels.
	LocalVector<uint32_t> histogram_of_id; // Plus one, 0 if there is none.
	histogram_of_id.resize_initialized(id_count);

	for (uint32_t i = 0; i < p_pixel_count; i++) {
		const Pixel &pixel = p_pixels[i];
		if (pixel.id >= id_count || !(pixel.uv_per_pixel > 0.0f)) {
			continue;
		}
		uint32_t &histogram = histogram_of_id[pixel.id];
		if (histogram == 0) {
			histograms.resize_initialized(histograms.size() + BIN_COUNT);
			histogram = histograms.size() / BIN_COUNT;
		}
		const float level = Math::log2(p_scale / pixel.uv_per_pixel) * BINS_PER_MIP;
		const uint32_t bin = level <= 0.0f ? 0 : (level >= BIN_COUNT - 1 ? BIN_COUNT - 1 : uint32_t(Math::ceil(level)));
		uint16_t &count = histograms[(histogram - 1) * BIN_COUNT + bin];
		count = MIN(count + 1, UINT16_MAX);
	}

	r_pixels_per_uv.clear();
	r_pixels_per_uv.resize_initialized(id_count);
	for (uint32_t id = 0; id < id_count; id++) {
		if (histogram_of_id[id] == 0) {
			continue;
		}
		const uint16_t *bins = &histograms[(histogram_of_id[id] - 1) * BIN_COUNT];
		uint32_t total = 0;
		for (uint32_t bin = 0; bin < BIN_COUNT; bin++) {
			total += bins[bin];
		}
		uint32_t outliers = MIN(total / PIXELS_PER_OUTLIER, MAX_OUTLIERS);
		uint32_t bin = BIN_COUNT - 1;
		while (bins[bin] <= outliers) {
			outliers -= bins[bin];
			bin--;
		}
		r_pixels_per_uv[id] = Math::pow(2.0f, float(bin) / BINS_PER_MIP);
	}
}
