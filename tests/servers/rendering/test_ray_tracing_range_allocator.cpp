/**************************************************************************/
/*  test_ray_tracing_range_allocator.cpp                                  */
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

TEST_FORCE_LINK(test_ray_tracing_range_allocator)

#include "servers/rendering/renderer_rd/environment/ray_tracing_range_allocator.h"

namespace TestRayTracingRangeAllocator {

using RendererRD::RayTracingRangeAllocator;

TEST_CASE("[RayTracingRangeAllocator] Allocates first fit and fails when full") {
	RayTracingRangeAllocator a;
	a.reset(100);
	CHECK(a.allocate(40) == 0);
	CHECK(a.allocate(40) == 40);
	CHECK(a.get_used() == 80);
	CHECK_MESSAGE(a.allocate(30) == RayTracingRangeAllocator::INVALID, "Only 20 elements are left.");
	CHECK(a.allocate(20) == 80);
	CHECK(a.get_free_range_count() == 0);
	CHECK(a.allocate(0) == RayTracingRangeAllocator::INVALID);
}

TEST_CASE("[RayTracingRangeAllocator] Frees coalesce with both neighbours") {
	RayTracingRangeAllocator a;
	a.reset(90);
	const uint32_t r0 = a.allocate(30);
	const uint32_t r1 = a.allocate(30);
	const uint32_t r2 = a.allocate(30);
	a.free(r0, 30);
	a.free(r2, 30);
	CHECK(a.get_free_range_count() == 2);
	a.free(r1, 30);
	CHECK_MESSAGE(a.get_free_range_count() == 1, "Freeing the middle range joins all three.");
	CHECK(a.get_largest_free() == 90);
	CHECK(a.get_used() == 0);
	CHECK(a.allocate(90) == 0);
}

TEST_CASE("[RayTracingRangeAllocator] Reuses holes before the tail") {
	RayTracingRangeAllocator a;
	a.reset(100);
	const uint32_t r0 = a.allocate(10);
	a.allocate(10);
	a.free(r0, 10);
	CHECK_MESSAGE(a.allocate(8) == 0, "First fit takes the hole at the start.");
	CHECK(a.allocate(5) == 20);
}

TEST_CASE("[RayTracingRangeAllocator] Growing keeps taken ranges and joins the tail") {
	RayTracingRangeAllocator a;
	a.reset(64);
	CHECK(a.allocate(60) == 0);
	CHECK(a.allocate(10) == RayTracingRangeAllocator::INVALID);

	const uint32_t target = RayTracingRangeAllocator::grown_capacity(a.get_capacity(), 10, 16);
	CHECK(target == 128);
	a.grow(target);
	CHECK(a.get_capacity() == 128);
	CHECK(a.get_used() == 60);
	CHECK_MESSAGE(a.get_free_range_count() == 1, "The old tail (4) and the added space (64) are one range.");
	CHECK(a.allocate(10) == 60);
}

TEST_CASE("[RayTracingRangeAllocator] Grown capacity always fits the request in the added tail") {
	CHECK(RayTracingRangeAllocator::grown_capacity(0, 5, 1024) == 1024);
	CHECK(RayTracingRangeAllocator::grown_capacity(0, 5000, 1024) == 8192);
	CHECK(RayTracingRangeAllocator::grown_capacity(1024, 1, 1024) == 2048);
	CHECK(RayTracingRangeAllocator::grown_capacity(1024, 3000, 1024) == 4096);
}

} // namespace TestRayTracingRangeAllocator
