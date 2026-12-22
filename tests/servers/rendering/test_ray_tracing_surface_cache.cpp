/**************************************************************************/
/*  test_ray_tracing_surface_cache.cpp                                    */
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

TEST_FORCE_LINK(test_ray_tracing_surface_cache)

#include "servers/rendering/renderer_rd/environment/ray_tracing_surface_cache.h"

namespace TestRayTracingSurfaceCache {

using RendererRD::RayTracingSurfaceCache;
using Rect = RayTracingSurfaceCache::Rect;

TEST_CASE("[RayTracingSurfaceCache] Packed rects stay inside the atlas and never touch") {
	const int size = 256;
	RayTracingSurfaceCache::Packer packer;
	packer.reset(size);

	LocalVector<Rect> rects;
	const Size2i sizes[] = { Size2i(30, 30), Size2i(4, 60), Size2i(60, 28), Size2i(16, 16), Size2i(7, 15) };
	Rect rect;
	for (int i = 0; packer.allocate(sizes[i % 5].x, sizes[i % 5].y, rect); i++) {
		CHECK(rect.w == sizes[i % 5].x);
		CHECK(rect.h == sizes[i % 5].y);
		rects.push_back(rect);
	}
	CHECK_MESSAGE(rects.size() > 20, "The atlas holds a useful number of rects before it is full.");

	bool inside = true;
	bool apart = true;
	for (uint32_t i = 0; i < rects.size(); i++) {
		const Rect &a = rects[i];
		// One texel of padding on every side, also at the border.
		inside = inside && a.x >= 1 && a.y >= 1 && a.x + a.w <= size - 1 && a.y + a.h <= size - 1;
		for (uint32_t j = 0; j < i; j++) {
			const Rect &b = rects[j];
			apart = apart && (a.x + a.w + 2 <= b.x || b.x + b.w + 2 <= a.x || a.y + a.h + 2 <= b.y || b.y + b.h + 2 <= a.y);
		}
	}
	CHECK(inside);
	CHECK_MESSAGE(apart, "Bilinear samples at the edge of one card never read another.");
}

TEST_CASE("[RayTracingSurfaceCache] The packer fills a shelf before it opens another") {
	RayTracingSurfaceCache::Packer packer;
	packer.reset(100);
	Rect rect;
	CHECK(packer.allocate(48, 18, rect));
	CHECK(rect.x == 1);
	CHECK(rect.y == 1);
	CHECK(packer.get_used_height() == 20);

	CHECK(packer.allocate(48, 10, rect));
	CHECK_MESSAGE(rect.y == 1, "A rect more than half as tall shares the shelf.");
	CHECK(rect.x == 51);
	CHECK(packer.get_used_height() == 20);

	CHECK(packer.allocate(10, 10, rect));
	CHECK_MESSAGE(rect.y == 21, "The first shelf is full.");
	CHECK(packer.allocate(10, 3, rect));
	CHECK_MESSAGE(rect.y == 33, "A rect less than half as tall as the shelf would waste it.");
}

TEST_CASE("[RayTracingSurfaceCache] The packer refuses what does not fit, and starts over after a reset") {
	RayTracingSurfaceCache::Packer packer;
	packer.reset(64);
	Rect rect;
	CHECK_FALSE(packer.allocate(63, 10, rect));
	CHECK_FALSE(packer.allocate(10, 63, rect));
	CHECK(packer.allocate(62, 62, rect));
	CHECK_FALSE(packer.allocate(1, 1, rect));

	packer.reset(64);
	CHECK(packer.get_used_height() == 0);
	CHECK(packer.allocate(1, 1, rect));
}

TEST_CASE("[RayTracingSurfaceCache] Card sizes follow the box's extent along each card's axes") {
	Size2i sizes[RayTracingSurfaceCache::CARD_COUNT];

	// Small box: 32 texels per unit. The +x and -x cards span y and z, the y cards z and x, the z cards x and y.
	RayTracingSurfaceCache::card_sizes(Vector3(1, 2, 0.5), sizes);
	CHECK(sizes[0] == Size2i(64, 16));
	CHECK(sizes[2] == Size2i(16, 32));
	CHECK(sizes[4] == Size2i(32, 64));
	for (int card = 0; card < RayTracingSurfaceCache::CARD_COUNT; card += 2) {
		CHECK_MESSAGE(sizes[card] == sizes[card + 1], "Opposite cards are the same size.");
	}
}

TEST_CASE("[RayTracingSurfaceCache] Card sizes are limited for large and thin boxes") {
	Size2i sizes[RayTracingSurfaceCache::CARD_COUNT];

	RayTracingSurfaceCache::card_sizes(Vector3(64, 32, 0.1), sizes);
	CHECK_MESSAGE(sizes[4] == Size2i(128, 64), "The longest side gets MAX_CARD texels, the others keep the proportions.");
	CHECK_MESSAGE(sizes[0] == Size2i(64, RayTracingSurfaceCache::MIN_CARD), "Thin sides keep a few texels.");

	RayTracingSurfaceCache::card_sizes(Vector3(0.01, 0.01, 0.01), sizes);
	CHECK(sizes[0] == Size2i(RayTracingSurfaceCache::MIN_CARD, RayTracingSurfaceCache::MIN_CARD));
}

} // namespace TestRayTracingSurfaceCache
