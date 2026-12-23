/**************************************************************************/
/*  test_final_gather.cpp                                                 */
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

TEST_FORCE_LINK(test_final_gather)

#include "servers/rendering/renderer_rd/environment/final_gather.h"

namespace TestFinalGather {

using RendererRD::FinalGather;

// Where a point lands on a target of p_size pixels.
static Vector2 to_pixels(const Projection &p_projection, const Vector3 &p_view_pos, const Size2i &p_size) {
	const Vector4 clip = p_projection.xform(Vector4(p_view_pos.x, p_view_pos.y, p_view_pos.z, 1.0));
	return (Vector2(clip.x, clip.y) / clip.w * 0.5 + Vector2(0.5, 0.5)) * Size2(p_size);
}

TEST_CASE("[FinalGather] What moved is drawn where the gather looks for it") {
	const Projection cameras[] = { Projection::create_perspective(70, 1.5, 0.05, 100), Projection::create_orthogonal_aspect(4, 1.5, 0.05, 100) };
	for (const Projection &camera : cameras) {
		for (const Size2i size : { Size2i(960, 540), Size2i(961, 541), Size2i(1, 1) }) {
			const Size2i gather_size = (size + Size2i(1, 1)) / 2;
			const Projection gather = FinalGather::get_gather_projection(camera, size);
			for (const Vector3 &pos : { Vector3(0, 0, -3), Vector3(0.4, -0.3, -2), Vector3(-1, 0.7, -9) }) {
				// The center of pixel 2 * x becomes the center of pixel x.
				const Vector2 pixel = to_pixels(camera, pos, size);
				const Vector2 expected = (pixel - Vector2(0.5, 0.5)) * 0.5 + Vector2(0.5, 0.5);
				CHECK(to_pixels(gather, pos, gather_size).distance_to(expected) < 0.001);
				CHECK_MESSAGE(gather.xform(Vector4(pos.x, pos.y, pos.z, 1.0)).z == doctest::Approx(camera.xform(Vector4(pos.x, pos.y, pos.z, 1.0)).z), "The depth has to stay the same.");
			}
		}
	}
}

} // namespace TestFinalGather
