/**************************************************************************/
/*  ray_tracing_geometry_table.h                                          */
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

#include "core/os/mutex.h"
#include "core/templates/local_vector.h"
#include "core/templates/rid.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_range_allocator.h"

namespace RendererRD {

// What the ray tracing scene knows about its geometry: where each one lies in the heaps and what its BLAS needs.
// Pure bookkeeping, like the allocators it holds: the scene creates the buffers and BLASes, so this is unit tested
// without a GPU.
class RayTracingGeometryTable {
public:
	using Move = RayTracingRangeAllocator::Move;

	static constexpr uint32_t INVALID = RayTracingRangeAllocator::INVALID;
	static constexpr uint32_t MIN_VERTICES = 64 * 1024;
	static constexpr uint32_t MIN_INDICES = 192 * 1024;

	struct Geometry {
		uint32_t vertex_offset = INVALID;
		uint32_t rest_vertex_offset = INVALID; // The undeformed vertices. Same as vertex_offset unless this is deformed.
		uint32_t vertex_count = 0;
		uint32_t index_offset = INVALID; // Of the mesh's own range, also if this is deformed.
		uint32_t index_count = 0;
		RID blas;
		bool built = false; // False while it waits in the build queue.
		bool blas_outdated = false; // The BLAS works, but its build inputs are in heaps that have been replaced.
		bool used = false;

		uint32_t deformed_count = 0; // The deformed geometries that use this one's ranges.

		// Only if deformed.
		uint32_t rest = INVALID; // The id of the mesh's geometry, which this is a deformed copy of.
		uint32_t updates = 0;
		uint64_t deform_version = 0; // The mesh instance's when it was last copied.
		uint64_t updated_frame = 0;

		bool is_deformed() const { return rest != INVALID; }
	};

	struct Capacity {
		uint32_t vertices = 0;
		uint32_t indices = 0;

		bool operator==(const Capacity &p_other) const { return vertices == p_other.vertices && indices == p_other.indices; }
	};

private:
	RayTracingRangeAllocator vertex_allocator;
	RayTracingRangeAllocator index_allocator;
	RayTracingHeapShrinker vertex_shrinker;
	RayTracingHeapShrinker index_shrinker;

	LocalVector<Geometry> geometries;
	// Threads that load meshes reserve ids too. The mutex guards these two; the rest is the render thread's.
	Mutex id_mutex;
	LocalVector<uint32_t> free_ids;
	uint32_t id_count = 0;
	LocalVector<uint32_t> build_queue;
	LocalVector<uint32_t> outdated; // May also hold ids that no longer are.
	uint32_t geometry_count = 0;
	uint32_t deformed_count = 0;
	uint32_t triangle_count = 0;

	void _add_entry(uint32_t p_id, const Geometry &p_geometry);
	void _free_entry(uint32_t p_id);

public:
	uint32_t size() const { return geometries.size(); } // Of the table: some entries may not be in use.
	Geometry &operator[](uint32_t p_id) { return geometries[p_id]; }
	const Geometry &operator[](uint32_t p_id) const { return geometries[p_id]; }
	bool has(uint32_t p_id) const { return p_id < geometries.size() && geometries[p_id].used; }
	bool is_built(uint32_t p_id) const { return p_id < geometries.size() && geometries[p_id].built; }

	uint32_t get_geometry_count() const { return geometry_count; }
	uint32_t get_deformed_count() const { return deformed_count; } // Of the geometries.
	uint32_t get_triangle_count() const { return triangle_count; }
	Capacity get_capacity() const { return { vertex_allocator.get_capacity(), index_allocator.get_capacity() }; }
	const LocalVector<uint32_t> &get_build_queue() const { return build_queue; }
	bool has_outdated() const { return !outdated.is_empty(); }

	void clear();

	// The capacity that add() needs for a geometry of this size.
	Capacity get_capacity_for(uint32_t p_vertex_count, uint32_t p_index_count) const;
	// Ranges keep their offsets. All BLASes must be freed first: they are queued for a new build.
	void grow(const Capacity &p_capacity);

	// Any thread may reserve the id of a geometry that is added later. Release it only if that never happens.
	uint32_t reserve_id();
	void release_id(uint32_t p_id);
	// Gives a reserved id its ranges and queues it for its first build. Returns false if the heaps are too small: the
	// geometry then stays empty, which means it is not traced, until it is removed.
	bool add(uint32_t p_id, uint32_t p_vertex_count, uint32_t p_index_count);
	// Adds a copy of p_rest with vertices of its own and returns its id, or INVALID if there is no room or p_rest is
	// empty. It shares the indices, and its hits also look up the undeformed vertices.
	uint32_t add_deformed(uint32_t p_rest);
	// Free the BLAS first. The ranges of a geometry with deformed copies, and its id, stay taken until the last of these
	// is removed, so the order does not matter.
	void remove(uint32_t p_id);
	void queue_build(uint32_t p_id);
	void clear_build_queue() { build_queue.clear(); }

	// Call once per frame. Returns the current capacity until a heap has been far too large for a while.
	Capacity update_shrinking();
	// Packs the heaps whose capacity gets smaller and gives the ranges to copy. Every BLAS becomes outdated.
	void shrink(const Capacity &p_capacity, LocalVector<Move> &r_vertex_moves, LocalVector<Move> &r_index_moves);
	// Queues outdated geometry for a build until it adds up to p_triangles.
	void queue_outdated(uint32_t p_triangles);
};

} // namespace RendererRD
