/**************************************************************************/
/*  test_ray_tracing_geometry_table.cpp                                   */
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

TEST_FORCE_LINK(test_ray_tracing_geometry_table)

#include "core/math/random_pcg.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_geometry_table.h"

namespace TestRayTracingGeometryTable {

using RendererRD::RayTracingGeometryTable;
using RendererRD::RayTracingHeapShrinker;

// The test runner has no RenderingDevice, so these do what RayTracingScene does around the table with plain arrays for
// the heaps and made-up BLASes. What the GPU makes of it (copies, builds, frames in flight) is not covered here.
class FakeScene {
	uint64_t next_blas = 1;

public:
	RayTracingGeometryTable table;
	LocalVector<uint32_t> vertex_heap; // Every element holds the id of the geometry it belongs to.
	LocalVector<uint32_t> index_heap;

	FakeScene() { grow({ RayTracingGeometryTable::MIN_VERTICES, RayTracingGeometryTable::MIN_INDICES }); }

	void grow(const RayTracingGeometryTable::Capacity &p_capacity) {
		if (p_capacity == table.get_capacity()) {
			return;
		}
		for (uint32_t i = 0; i < table.size(); i++) {
			table[i].blas = RID();
		}
		table.grow(p_capacity);
		vertex_heap.resize(p_capacity.vertices);
		index_heap.resize(p_capacity.indices);
	}

	uint32_t add(uint32_t p_vertices, uint32_t p_indices) {
		grow(table.get_capacity_for(p_vertices, p_indices));
		const uint32_t id = table.reserve_id();
		REQUIRE(table.add(id, p_vertices, p_indices));
		for (uint32_t i = 0; i < p_vertices; i++) {
			vertex_heap[table[id].vertex_offset + i] = id;
		}
		for (uint32_t i = 0; i < p_indices; i++) {
			index_heap[table[id].index_offset + i] = id;
		}
		return id;
	}

	uint32_t add_deformed(uint32_t p_rest) {
		grow(table.get_capacity_for(table[p_rest].vertex_count, 0));
		const uint32_t id = table.add_deformed(p_rest);
		REQUIRE(id != RayTracingGeometryTable::INVALID);
		for (uint32_t i = 0; i < table[id].vertex_count; i++) {
			vertex_heap[table[id].vertex_offset + i] = id;
		}
		return id;
	}

	void build() {
		for (uint32_t id : table.get_build_queue()) {
			RayTracingGeometryTable::Geometry &g = table[id];
			CHECK(g.used);
			if (g.blas_outdated || g.blas.is_null()) {
				g.blas = RID::from_uint64(next_blas++);
				g.blas_outdated = false;
			}
			g.built = true;
		}
		table.clear_build_queue();
	}

	static LocalVector<uint32_t> moved(const LocalVector<uint32_t> &p_heap, uint32_t p_capacity, const LocalVector<RayTracingGeometryTable::Move> &p_moves) {
		LocalVector<uint32_t> heap;
		heap.resize(p_capacity);
		for (const RayTracingGeometryTable::Move &move : p_moves) {
			for (uint32_t i = 0; i < move.size; i++) {
				heap[move.to + i] = p_heap[move.from + i];
			}
		}
		return heap;
	}

	// Returns whether the heaps shrank.
	bool frame() {
		const RayTracingGeometryTable::Capacity old = table.get_capacity();
		const RayTracingGeometryTable::Capacity capacity = table.update_shrinking();
		if (capacity == old) {
			return false;
		}
		LocalVector<RayTracingGeometryTable::Move> vertex_moves;
		LocalVector<RayTracingGeometryTable::Move> index_moves;
		table.shrink(capacity, vertex_moves, index_moves);
		if (capacity.vertices < old.vertices) {
			vertex_heap = moved(vertex_heap, capacity.vertices, vertex_moves);
		}
		if (capacity.indices < old.indices) {
			index_heap = moved(index_heap, capacity.indices, index_moves);
		}
		return true;
	}

	static bool holds(const LocalVector<uint32_t> &p_heap, uint32_t p_offset, uint32_t p_count, uint32_t p_id) {
		for (uint32_t i = 0; i < p_count; i++) {
			if (p_heap[p_offset + i] != p_id) {
				return false;
			}
		}
		return true;
	}

	bool is_intact() const {
		for (uint32_t id = 0; id < table.size(); id++) {
			const RayTracingGeometryTable::Geometry &g = table[id];
			if (!g.used) {
				continue;
			}
			const uint32_t rest = g.is_deformed() ? g.rest : id;
			if (!holds(vertex_heap, g.vertex_offset, g.vertex_count, id) || !holds(vertex_heap, g.rest_vertex_offset, g.vertex_count, rest) || !holds(index_heap, g.index_offset, g.index_count, rest)) {
				return false;
			}
		}
		return true;
	}
};

TEST_CASE("[RayTracingGeometryTable] Loading and freeing hundreds of meshes leaves nothing behind") {
	FakeScene scene;
	RandomPCG random(42);
	RayTracingGeometryTable::Capacity peak;
	for (int round = 0; round < 6; round++) {
		LocalVector<uint32_t> ids;
		uint32_t triangles = 0;
		for (int i = 0; i < 400; i++) {
			// The same meshes each round.
			const uint32_t index_count = 3 * (100 + (i * 37) % 900);
			ids.push_back(scene.add(50 + (i * 53) % 700, index_count));
			triangles += index_count / 3;
			if (i % 50 == 0) {
				scene.build();
			}
		}
		CHECK(scene.table.get_geometry_count() == 400);
		CHECK(scene.table.get_triangle_count() == triangles);
		CHECK(scene.is_intact());
		if (round == 0) {
			peak = scene.table.get_capacity();
		}
		CHECK_MESSAGE(scene.table.get_capacity() == peak, "The heaps do not creep up.");

		// In any order, and half of them before they were ever built.
		if (round % 2 == 0) {
			scene.build();
		}
		while (!ids.is_empty()) {
			const uint32_t at = random.rand(ids.size());
			scene.table.remove(ids[at]);
			ids.remove_at_unordered(at);
		}
		CHECK(scene.table.get_geometry_count() == 0);
		CHECK(scene.table.get_triangle_count() == 0);
		CHECK(scene.table.get_build_queue().is_empty());
		CHECK_MESSAGE(scene.table.size() == 400, "Ids are used again.");
	}

	for (uint32_t i = 0; i < RayTracingHeapShrinker::DELAY_FRAMES; i++) {
		scene.frame();
	}
	const RayTracingGeometryTable::Capacity minimum = { RayTracingGeometryTable::MIN_VERTICES, RayTracingGeometryTable::MIN_INDICES };
	CHECK_MESSAGE(scene.table.get_capacity() == minimum, "Left empty, the heaps give their memory back.");
}

TEST_CASE("[RayTracingGeometryTable] Shrinking keeps every geometry's data and replaces the BLASes bit by bit") {
	FakeScene scene;
	LocalVector<uint32_t> kept;
	LocalVector<uint32_t> freed;
	for (int i = 0; i < 300; i++) {
		(i % 10 == 0 ? kept : freed).push_back(scene.add(3000 + i, 3 * (4000 + i)));
	}
	scene.build();
	const RayTracingGeometryTable::Capacity peak = scene.table.get_capacity();
	for (uint32_t id : freed) {
		scene.table.remove(id);
	}
	const RID first_blas = scene.table[kept[1]].blas;
	uint32_t frames = 1;
	while (!scene.frame()) {
		CHECK(scene.table.get_capacity() == peak);
		REQUIRE(frames < 1000);
		frames++;
	}
	CHECK(frames == RayTracingHeapShrinker::DELAY_FRAMES);
	CHECK(scene.table.get_capacity().vertices <= peak.vertices / 2);
	CHECK(scene.table.get_capacity().indices <= peak.indices / 2);
	CHECK(scene.is_intact());
	CHECK(scene.table.is_built(kept[1]));
	CHECK_MESSAGE(scene.table[kept[1]].blas == first_blas, "Rays still use the old BLASes.");
	CHECK(scene.table.has_outdated());

	SUBCASE("Within a budget per frame") {
		int batches = 0;
		while (scene.table.has_outdated()) {
			scene.table.queue_outdated(40000);
			CHECK(scene.table.get_build_queue().size() == 10);
			scene.build();
			batches++;
			REQUIRE(batches < 100);
		}
		CHECK(batches == 3);
	}

	SUBCASE("With meshes freed, added and changed meanwhile") {
		scene.table.remove(kept[0]);
		scene.table.remove(kept[29]);
		const uint32_t added = scene.add(100, 300); // Takes over an id that is waiting for a new BLAS.
		CHECK(added == kept[29]);
		scene.table.queue_build(kept[5]); // New positions.
		scene.table.queue_outdated(UINT32_MAX);
		CHECK_MESSAGE(scene.table.get_build_queue().size() == 29, "Each once.");
		scene.build();
		CHECK_FALSE(scene.table.has_outdated());
	}

	SUBCASE("With the heaps growing again meanwhile") {
		scene.add(peak.vertices, peak.indices);
		CHECK_FALSE_MESSAGE(scene.table.has_outdated(), "Growing replaces every BLAS at once.");
		CHECK(scene.table.get_build_queue().size() == 31);
		scene.build();
	}

	CHECK(scene.is_intact());
	for (uint32_t id = 0; id < scene.table.size(); id++) {
		const RayTracingGeometryTable::Geometry &g = scene.table[id];
		CHECK(g.built == g.used);
		CHECK_FALSE(g.blas_outdated);
		CHECK(g.blas.is_valid() == g.used);
		CHECK((g.blas != first_blas || !g.used));
	}
}

TEST_CASE("[RayTracingGeometryTable] Deformed geometry shares its mesh's indices, whichever is removed first") {
	FakeScene scene;
	const RayTracingGeometryTable::Capacity capacity = scene.table.get_capacity();
	const uint32_t mesh = scene.add(1000, 3000);
	const uint32_t first = scene.add_deformed(mesh);
	const uint32_t second = scene.add_deformed(mesh);
	scene.build();

	CHECK_FALSE(scene.table[mesh].is_deformed());
	CHECK(scene.table[mesh].rest_vertex_offset == scene.table[mesh].vertex_offset);
	CHECK(scene.table[first].is_deformed());
	CHECK(scene.table[first].rest_vertex_offset == scene.table[mesh].vertex_offset);
	CHECK(scene.table[first].vertex_offset != scene.table[mesh].vertex_offset);
	CHECK(scene.table[first].vertex_offset != scene.table[second].vertex_offset);
	CHECK(scene.table[first].index_offset == scene.table[mesh].index_offset);
	CHECK(scene.table[second].index_offset == scene.table[mesh].index_offset);
	CHECK(scene.table.get_geometry_count() == 3);
	CHECK(scene.table.get_deformed_count() == 2);
	CHECK(scene.table.get_triangle_count() == 3000);
	CHECK(scene.is_intact());

	SUBCASE("The deformed ones first") {
		scene.table.remove(first);
		scene.table.remove(second);
		CHECK(scene.table.get_deformed_count() == 0);
		CHECK_MESSAGE(scene.is_intact(), "The mesh keeps its indices.");
		scene.add(1000, 3000);
		CHECK(scene.is_intact());
		scene.table.remove(mesh);
		CHECK(scene.table.get_geometry_count() == 1);
	}

	SUBCASE("The mesh first") {
		scene.table.remove(mesh);
		CHECK_FALSE(scene.table.has(mesh));
		CHECK_FALSE(scene.table.is_built(mesh));
		CHECK(scene.table.get_geometry_count() == 2);
		CHECK(scene.table.get_triangle_count() == 2000);
		const uint32_t other = scene.add(1000, 3000);
		CHECK_MESSAGE(other != mesh, "Its id and ranges are still in use.");
		CHECK(scene.is_intact());
		scene.table.remove(first);
		CHECK(scene.add(500, 1500) == first);
		CHECK(scene.is_intact());
		scene.table.remove(second);
		CHECK(scene.table.get_deformed_count() == 0);
		scene.add(1000, 3000);
		CHECK_MESSAGE(scene.add(1000, 3000) < 5, "The last one gave back the mesh's id.");
		CHECK(scene.is_intact());
	}

	SUBCASE("The mesh first, before anything was built again") {
		scene.table.queue_build(mesh);
		scene.table.queue_build(second);
		scene.table.remove(mesh);
		CHECK(scene.table.get_build_queue().size() == 1);
		scene.table.remove(second);
		CHECK(scene.table.get_build_queue().is_empty());
		CHECK(scene.is_intact());
	}

	for (uint32_t id = 0; id < scene.table.size(); id++) {
		if (scene.table.has(id)) {
			scene.table.remove(id);
		}
	}
	CHECK(scene.table.get_geometry_count() == 0);
	CHECK(scene.table.get_triangle_count() == 0);
	CHECK_MESSAGE(scene.table.add(scene.table.reserve_id(), capacity.vertices, capacity.indices), "Every range was given back, once.");
}

TEST_CASE("[RayTracingGeometryTable] Ids reserved by loading threads stay out of the way until they are added") {
	FakeScene scene;
	const uint32_t mesh = scene.add(1000, 3000);
	const uint32_t waiting = scene.table.reserve_id();
	const uint32_t dropped = scene.table.reserve_id();
	const uint32_t deformed = scene.add_deformed(mesh);
	CHECK(deformed != waiting);
	CHECK(deformed != dropped);
	CHECK_FALSE(scene.table.has(waiting));
	CHECK_FALSE(scene.table.is_built(waiting));
	CHECK(scene.table.get_geometry_count() == 2);
	scene.build();

	scene.table.release_id(dropped); // Its mesh was freed before the upload.
	CHECK(scene.add(500, 1500) == dropped);

	// Added after the heaps moved, below an id that is in use already.
	scene.add(scene.table.get_capacity().vertices, 3);
	REQUIRE(scene.table.add(waiting, 100, 300));
	CHECK(scene.table.has(waiting));
	CHECK(scene.table.has(deformed));
	CHECK(scene.table[deformed].rest == mesh);
}

TEST_CASE("[RayTracingGeometryTable] Geometry without room stays empty until it is removed") {
	FakeScene scene;
	const RayTracingGeometryTable::Capacity capacity = scene.table.get_capacity();
	for (const RayTracingGeometryTable::Capacity &size : { RayTracingGeometryTable::Capacity{ capacity.vertices + 1, 3 }, RayTracingGeometryTable::Capacity{ 3, capacity.indices + 1 } }) {
		const uint32_t id = scene.table.reserve_id();
		CHECK_FALSE(scene.table.add(id, size.vertices, size.indices));
		CHECK(scene.table.has(id));
		CHECK(scene.table.get_build_queue().is_empty());
		CHECK(scene.table.get_triangle_count() == 0);
		CHECK(scene.table.add_deformed(id) == RayTracingGeometryTable::INVALID);
		scene.table.remove(id);
		CHECK(scene.table.reserve_id() == id);
		scene.table.release_id(id);
	}
	CHECK_MESSAGE(scene.table.add(scene.table.reserve_id(), capacity.vertices, capacity.indices), "The ranges it did get were given back.");
}

TEST_CASE("[RayTracingGeometryTable] Shrinking moves deformed geometry along with its mesh") {
	FakeScene scene;
	LocalVector<uint32_t> fillers;
	LocalVector<uint32_t> meshes;
	LocalVector<uint32_t> deformed;
	for (int i = 0; i < 10; i++) {
		// Fillers before each mesh and between it and its copies, so that all of them move, by different distances.
		fillers.push_back(scene.add(30000, 90000));
		meshes.push_back(scene.add(1000 + i, 3000));
		fillers.push_back(scene.add(30000, 90000));
		deformed.push_back(scene.add_deformed(meshes[i]));
		deformed.push_back(scene.add_deformed(meshes[i]));
	}
	scene.build();
	for (uint32_t id : fillers) {
		scene.table.remove(id);
	}
	scene.table.remove(meshes[4]); // Its copies stay.
	const RayTracingGeometryTable::Geometry before = scene.table[deformed[18]];
	uint32_t frames = 0;
	while (!scene.frame()) {
		REQUIRE(frames < 1000);
		frames++;
	}

	const RayTracingGeometryTable::Geometry &after = scene.table[deformed[18]];
	CHECK(after.vertex_offset != before.vertex_offset);
	CHECK(after.rest_vertex_offset != before.rest_vertex_offset);
	CHECK(after.index_offset != before.index_offset);
	CHECK(before.vertex_offset - after.vertex_offset != before.rest_vertex_offset - after.rest_vertex_offset);
	for (uint32_t id : deformed) {
		const RayTracingGeometryTable::Geometry &g = scene.table[id];
		CHECK(g.rest_vertex_offset == scene.table[g.rest].vertex_offset);
		CHECK(g.index_offset == scene.table[g.rest].index_offset);
		CHECK_MESSAGE(g.blas_outdated, "Has to be built again, not refit.");
		CHECK(g.built);
	}
	CHECK(scene.is_intact());

	// One moves on before its turn comes: it is built again at once, and only that once.
	const RID old_blas = scene.table[deformed[0]].blas;
	scene.table.queue_build(deformed[0]);
	scene.build();
	const RID new_blas = scene.table[deformed[0]].blas;
	CHECK(new_blas != old_blas);
	CHECK_FALSE(scene.table[deformed[0]].blas_outdated);
	scene.table.queue_outdated(UINT32_MAX);
	CHECK(scene.table.get_build_queue().size() == 28);
	scene.build();
	CHECK(scene.table[deformed[0]].blas == new_blas);
	CHECK_FALSE(scene.table.has_outdated());

	// The ranges that were only kept for the copies are given back from their new place.
	scene.table.remove(deformed[8]);
	scene.table.remove(deformed[9]);
	for (int i = 0; i < 10; i++) {
		scene.add(1000, 3000);
	}
	CHECK(scene.is_intact());
}

} // namespace TestRayTracingGeometryTable
