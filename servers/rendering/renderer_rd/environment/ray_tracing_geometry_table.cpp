/**************************************************************************/
/*  ray_tracing_geometry_table.cpp                                        */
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

#include "ray_tracing_geometry_table.h"

using namespace RendererRD;

void RayTracingGeometryTable::clear() {
	vertex_allocator = RayTracingRangeAllocator();
	index_allocator = RayTracingRangeAllocator();
	vertex_shrinker = RayTracingHeapShrinker();
	index_shrinker = RayTracingHeapShrinker();
	geometries.clear();
	build_queue.clear();
	outdated.clear();
	geometry_count = 0;
	deformed_count = 0;
	triangle_count = 0;

	MutexLock lock(id_mutex);
	free_ids.clear();
	id_count = 0;
}

RayTracingGeometryTable::Capacity RayTracingGeometryTable::get_capacity_for(uint32_t p_vertex_count, uint32_t p_index_count) const {
	Capacity capacity = get_capacity();
	if (vertex_allocator.get_largest_free() < p_vertex_count) {
		capacity.vertices = RayTracingRangeAllocator::grown_capacity(capacity.vertices, p_vertex_count, MIN_VERTICES);
	}
	if (index_allocator.get_largest_free() < p_index_count) {
		capacity.indices = RayTracingRangeAllocator::grown_capacity(capacity.indices, p_index_count, MIN_INDICES);
	}
	return capacity;
}

void RayTracingGeometryTable::grow(const Capacity &p_capacity) {
	vertex_allocator.grow(p_capacity.vertices);
	index_allocator.grow(p_capacity.indices);
	for (uint32_t i = 0; i < geometries.size(); i++) {
		geometries[i].blas_outdated = false;
		queue_build(i);
	}
	outdated.clear();
}

uint32_t RayTracingGeometryTable::reserve_id() {
	MutexLock lock(id_mutex);
	if (free_ids.is_empty()) {
		return id_count++;
	}
	const uint32_t id = free_ids[free_ids.size() - 1];
	free_ids.resize(free_ids.size() - 1);
	return id;
}

void RayTracingGeometryTable::release_id(uint32_t p_id) {
	MutexLock lock(id_mutex);
	free_ids.push_back(p_id);
}

bool RayTracingGeometryTable::add(uint32_t p_id, uint32_t p_vertex_count, uint32_t p_index_count) {
	Geometry g;
	g.vertex_offset = vertex_allocator.allocate(p_vertex_count);
	g.index_offset = index_allocator.allocate(p_index_count);
	if (g.vertex_offset == INVALID || g.index_offset == INVALID) {
		vertex_allocator.free(g.vertex_offset, p_vertex_count);
		index_allocator.free(g.index_offset, p_index_count);
		_add_entry(p_id, Geometry());
		return false;
	}
	g.rest_vertex_offset = g.vertex_offset;
	g.vertex_count = p_vertex_count;
	g.index_count = p_index_count;
	_add_entry(p_id, g);
	build_queue.push_back(p_id);
	return true;
}

uint32_t RayTracingGeometryTable::add_deformed(uint32_t p_rest) {
	const Geometry rest = geometries[p_rest];
	if (rest.vertex_count == 0) {
		return INVALID;
	}
	Geometry g;
	g.vertex_offset = vertex_allocator.allocate(rest.vertex_count);
	if (g.vertex_offset == INVALID) {
		return INVALID;
	}
	g.rest_vertex_offset = rest.vertex_offset;
	g.vertex_count = rest.vertex_count;
	g.index_offset = rest.index_offset;
	g.index_count = rest.index_count;
	g.rest = p_rest;

	const uint32_t id = reserve_id();
	_add_entry(id, g);
	build_queue.push_back(id);
	geometries[p_rest].deformed_count++;
	deformed_count++;
	return id;
}

void RayTracingGeometryTable::_add_entry(uint32_t p_id, const Geometry &p_geometry) {
	if (p_id >= geometries.size()) {
		geometries.resize(p_id + 1); // Smaller ids may be reserved for geometry that is still to be added.
	}
	geometries[p_id] = p_geometry;
	geometries[p_id].used = true;
	geometry_count++;
	triangle_count += p_geometry.index_count / 3;
}

void RayTracingGeometryTable::remove(uint32_t p_id) {
	Geometry &g = geometries[p_id];
	if (!g.built) {
		build_queue.erase(p_id);
	}
	g.used = false;
	g.built = false;
	g.blas = RID();
	g.blas_outdated = false;
	geometry_count--;
	triangle_count -= g.index_count / 3;

	if (g.is_deformed()) {
		const uint32_t rest = g.rest;
		_free_entry(p_id);
		deformed_count--;
		geometries[rest].deformed_count--;
		if (!geometries[rest].used && geometries[rest].deformed_count == 0) {
			_free_entry(rest);
		}
	} else if (g.deformed_count == 0) {
		_free_entry(p_id);
	}
}

void RayTracingGeometryTable::_free_entry(uint32_t p_id) {
	Geometry &g = geometries[p_id];
	vertex_allocator.free(g.vertex_offset, g.vertex_count);
	if (!g.is_deformed()) {
		index_allocator.free(g.index_offset, g.index_count);
	}
	g = Geometry();
	release_id(p_id);
}

void RayTracingGeometryTable::queue_build(uint32_t p_id) {
	Geometry &g = geometries[p_id];
	if (g.used && g.built) {
		g.built = false;
		build_queue.push_back(p_id);
	}
}

RayTracingGeometryTable::Capacity RayTracingGeometryTable::update_shrinking() {
	Capacity capacity;
	capacity.vertices = vertex_shrinker.update(vertex_allocator.get_used(), vertex_allocator.get_capacity(), MIN_VERTICES);
	capacity.indices = index_shrinker.update(index_allocator.get_used(), index_allocator.get_capacity(), MIN_INDICES);
	return capacity;
}

void RayTracingGeometryTable::shrink(const Capacity &p_capacity, LocalVector<Move> &r_vertex_moves, LocalVector<Move> &r_index_moves) {
	const bool vertices_shrink = p_capacity.vertices < vertex_allocator.get_capacity();
	const bool indices_shrink = p_capacity.indices < index_allocator.get_capacity();
	if (vertices_shrink) {
		vertex_allocator.compact(p_capacity.vertices, r_vertex_moves);
	}
	if (indices_shrink) {
		index_allocator.compact(p_capacity.indices, r_index_moves);
	}
	for (uint32_t i = 0; i < geometries.size(); i++) {
		Geometry &g = geometries[i];
		if (g.vertex_offset == INVALID) {
			continue; // Free. One that is only kept for its deformed copies moves too.
		}
		if (vertices_shrink) {
			g.vertex_offset = RayTracingRangeAllocator::moved_offset(r_vertex_moves, g.vertex_offset);
			g.rest_vertex_offset = RayTracingRangeAllocator::moved_offset(r_vertex_moves, g.rest_vertex_offset);
		}
		if (indices_shrink) {
			g.index_offset = RayTracingRangeAllocator::moved_offset(r_index_moves, g.index_offset);
		}
		if (g.blas.is_valid() && !g.blas_outdated) {
			g.blas_outdated = true;
			outdated.push_back(i);
		}
	}
}

void RayTracingGeometryTable::queue_outdated(uint32_t p_triangles) {
	uint32_t triangles = 0;
	while (!outdated.is_empty() && triangles < p_triangles) {
		const uint32_t id = outdated[outdated.size() - 1];
		outdated.resize(outdated.size() - 1);
		if (geometries[id].blas_outdated) {
			triangles += geometries[id].index_count / 3;
			queue_build(id); // Not needed if it is queued already, for new positions.
		}
	}
}
