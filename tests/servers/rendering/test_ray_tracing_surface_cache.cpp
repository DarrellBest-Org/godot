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

TEST_CASE("[RayTracingSurfaceCache] Released rects make room for rects of any size") {
	const int size = 256;
	RayTracingSurfaceCache::Packer packer;
	packer.reset(size);
	LocalVector<Rect> rects;
	Rect rect;
	const auto fill = [&](Size2i p_first, Size2i p_second) {
		rects.clear();
		for (int i = 0; packer.allocate(i % 2 ? p_second.x : p_first.x, i % 2 ? p_second.y : p_first.y, rect); i++) {
			rects.push_back(rect);
		}
		return rects.size();
	};

	const uint32_t small = fill(Size2i(14, 14), Size2i(30, 9));
	// A hole takes a rect of the same size again.
	const Rect hole = rects[small / 2];
	packer.release(hole);
	CHECK(packer.allocate(hole.w, hole.h, rect));
	CHECK(rect.x == hole.x);
	CHECK(rect.y == hole.y);
	CHECK_FALSE(packer.allocate(hole.w, hole.h, rect));

	// Released in an order that leaves holes on every shelf first.
	for (uint32_t start = 0; start < 3; start++) {
		for (uint32_t i = start; i < rects.size(); i += 3) {
			packer.release(rects[i]);
		}
	}
	CHECK_MESSAGE(packer.get_used_height() == 0, "Everything released is an empty atlas.");
	CHECK(packer.allocate(size - 2, size - 2, rect));
	packer.release(rect);
	CHECK(fill(Size2i(14, 14), Size2i(30, 9)) == small);

	// Emptying the middle of a full atlas leaves room for something taller than any shelf was.
	for (const Rect &r : rects) {
		if (r.y > 60 && r.y < 180) {
			packer.release(r);
		}
	}
	CHECK(packer.allocate(size - 2, 80, rect));
	for (const Rect &r : rects) {
		if (r.y <= 60 || r.y >= 180) {
			CHECK_FALSE(Rect2i(r.x, r.y, r.w, r.h).intersects(Rect2i(rect.x, rect.y, rect.w, rect.h)));
		}
	}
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

TEST_CASE("[RayTracingSurfaceCache] Recaptures follow single changes at once and constant ones rarely") {
	RayTracingSurfaceCache::RecaptureThrottle throttle;
	throttle.captured(100);
	CHECK_MESSAGE(throttle.is_due(1000), "Left alone for long, so there is nothing to wait for.");
	throttle.captured(1000);
	CHECK_FALSE(throttle.is_due(1001));

	// A parameter that is set every frame.
	uint32_t captures = 0;
	uint64_t last = 1000;
	uint64_t longest = 0;
	for (uint64_t frame = 1001; frame < 1000 + 640; frame++) {
		if (throttle.is_due(frame)) {
			longest = MAX(longest, frame - last);
			last = frame;
			throttle.captured(frame);
			captures++;
		}
	}
	CHECK(captures > 8);
	CHECK(captures <= 14);
	CHECK(longest == RayTracingSurfaceCache::RecaptureThrottle::MAX_INTERVAL);

	// The last value it is set to is captured too.
	uint64_t frame = last + 1;
	while (!throttle.is_due(frame)) {
		frame++;
	}
	CHECK(frame - last == RayTracingSurfaceCache::RecaptureThrottle::MAX_INTERVAL);
	throttle.captured(frame);

	CHECK_MESSAGE(throttle.is_due(frame + 500), "Calm again.");
}

TEST_CASE("[RayTracingSurfaceCache] Overrides come before the instance's materials and those before the mesh's") {
	const RID override_material = RID::from_uint64(1);
	const RID instance_material = RID::from_uint64(2);
	const RID mesh_materials[3] = { RID::from_uint64(3), RID::from_uint64(4), RID::from_uint64(5) };
	const Vector<RID> instance_materials = { instance_material, RID() }; // May hold fewer than the mesh has surfaces.
	CHECK(RayTracingSurfaceCache::get_surface_material(override_material, instance_materials, mesh_materials, 0) == override_material);
	CHECK(RayTracingSurfaceCache::get_surface_material(RID(), instance_materials, mesh_materials, 0) == instance_material);
	CHECK(RayTracingSurfaceCache::get_surface_material(RID(), instance_materials, mesh_materials, 1) == mesh_materials[1]);
	CHECK(RayTracingSurfaceCache::get_surface_material(RID(), instance_materials, mesh_materials, 2) == mesh_materials[2]);
}

} // namespace TestRayTracingSurfaceCache
