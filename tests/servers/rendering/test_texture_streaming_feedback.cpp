/**************************************************************************/
/*  test_texture_streaming_feedback.cpp                                     */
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

#include "tests/test_macros.h"

TEST_FORCE_LINK(test_texture_streaming_feedback)

#include "servers/rendering/storage/texture_streaming_feedback.h"

namespace TestTextureStreamingFeedback {

using Pixel = TextureStreamingFeedback::Pixel;

static constexpr float QUARTER_MIP = 1.1893f; // 2^(1/4)

static uint32_t _id(uint32_t p_material, uint32_t p_slot) {
	return p_material << TextureStreamingFeedback::SLOT_BITS | p_slot;
}

static LocalVector<float> _reduce(const LocalVector<Pixel> &p_pixels, uint32_t p_material_count, float p_scale = 1.0f) {
	LocalVector<float> result;
	TextureStreamingFeedback::reduce(p_pixels.ptr(), p_pixels.size(), p_material_count, p_scale, result);
	return result;
}

TEST_CASE("[TextureStreamingFeedback] Reports the finest use of each texture") {
	const LocalVector<float> result = _reduce({ { _id(0, 0), 1.0f / 100 }, { _id(0, 0), 1.0f / 300 }, { _id(1, 5), 1.0f / 50 }, {} }, 2);
	CHECK(result.size() == 2 * TextureStreamingFeedback::SLOT_COUNT);
	CHECK(result[_id(0, 0)] >= 300.0f);
	CHECK(result[_id(0, 0)] <= 300.0f * QUARTER_MIP);
	CHECK(result[_id(1, 5)] >= 50.0f);
	CHECK(result[_id(1, 5)] <= 50.0f * QUARTER_MIP);
	CHECK(result[_id(0, 1)] == 0.0f);
	CHECK(result[_id(1, 0)] == 0.0f);
}

TEST_CASE("[TextureStreamingFeedback] Takes the size of the feedback pixels into account") {
	const LocalVector<float> result = _reduce({ { _id(0, 0), 8.0f / 256 } }, 1, 8.0f);
	CHECK(result[0] == doctest::Approx(256.0f));
}

TEST_CASE("[TextureStreamingFeedback] A few broken pixels on a large surface don't count") {
	LocalVector<Pixel> pixels;
	for (int i = 0; i < 200; i++) {
		pixels.push_back({ _id(0, 0), 1.0f / 64 });
	}
	pixels.push_back({ _id(0, 0), 1.0f / 9000 });
	pixels.push_back({ _id(0, 0), 1.0f / 8000 });
	CHECK(_reduce(pixels, 1)[0] == doctest::Approx(64.0f));

	pixels.push_back({ _id(0, 0), 1.0f / 4096 });
	CHECK_MESSAGE(_reduce(pixels, 1)[0] == doctest::Approx(4096.0f), "Three of them could be a small object up close.");
	CHECK_MESSAGE(_reduce({ { _id(0, 0), 1.0f / 4096 } }, 1)[0] == doctest::Approx(4096.0f), "So could a single one with nothing around it.");
}

TEST_CASE("[TextureStreamingFeedback] Ignores the materials that didn't get a number") {
	const uint32_t count = TextureStreamingFeedback::MAX_MATERIALS;
	const LocalVector<float> result = _reduce({ { _id(TextureStreamingFeedback::IGNORED_MATERIAL, 0), 1.0f / 4096 }, { _id(count - 1, 2), 1.0f / 64 } }, count);
	CHECK(result[0] == 0.0f);
	CHECK(result[_id(count - 1, 2)] == doctest::Approx(64.0f));
}

TEST_CASE("[TextureStreamingFeedback] Ignores garbage") {
	const float nan = NAN;
	const LocalVector<float> result = _reduce({ { _id(7, 0), 1.0f }, { _id(0, 1), nan }, { _id(0, 2), -1.0f }, { _id(0, 3), 1e-9f }, { _id(0, 4), 1e20f } }, 1);
	CHECK(result.size() == TextureStreamingFeedback::SLOT_COUNT);
	CHECK(result[1] == 0.0f);
	CHECK(result[2] == 0.0f);
	CHECK_MESSAGE(result[3] > 32768.0f, "A single texel stretched over the surface asks for everything.");
	CHECK(result[4] == 1.0f);
}

} // namespace TestTextureStreamingFeedback
