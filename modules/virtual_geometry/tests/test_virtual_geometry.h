/**************************************************************************/
/*  test_virtual_geometry.h                                               */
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

#include "../virtual_geometry_budget.h"
#include "../virtual_geometry_builder.h"
#include "../virtual_geometry_culler.h"
#include "../virtual_geometry_pages.h"
#include "../virtual_geometry_residency.h"
#include "../virtual_mesh.h"
#include "../virtual_mesh_instance_3d.h"
#include "../virtual_multi_mesh_instance_3d.h"

#include "core/math/face3.h"
#include "core/math/random_pcg.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"
#include "core/templates/pair.h"
#include "scene/3d/camera_3d.h"
#include "scene/3d/skeleton_3d.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"
#include "scene/resources/3d/skin.h"
#include "scene/resources/mesh.h"
#include "tests/test_macros.h"
#include "tests/test_tools.h"

#ifdef TOOLS_ENABLED
#include "../editor/virtual_geometry_import_plugin.h"

#include "scene/3d/importer_mesh_instance_3d.h"
#include "scene/3d/mesh_instance_3d.h"
#include "scene/animation/animation_player.h"
#include "scene/resources/3d/importer_mesh.h"
#include "scene/resources/material.h"
#endif

#include <cfloat>

namespace TestVirtualGeometry {

// A bumpy height-field grid: open borders (so cracks show up as new border
// edges) and enough curvature that simplification has error to report.
inline Array make_grid_arrays(int p_cells, float p_size = 10.0f) {
	PackedVector3Array vertices;
	PackedVector3Array normals;
	PackedVector2Array uvs;
	PackedInt32Array indices;
	const int n = p_cells + 1;
	for (int z = 0; z < n; z++) {
		for (int x = 0; x < n; x++) {
			const float u = float(x) / p_cells;
			const float v = float(z) / p_cells;
			const float h = 0.3f * Math::sin(u * 13.0f) * Math::cos(v * 11.0f) + 0.05f * Math::sin(u * 71.0f + v * 53.0f);
			vertices.push_back(Vector3(u * p_size, h, v * p_size));
			normals.push_back(Vector3(0, 1, 0));
			uvs.push_back(Vector2(u, v));
		}
	}
	for (int z = 0; z < p_cells; z++) {
		for (int x = 0; x < p_cells; x++) {
			const int a = z * n + x;
			indices.push_back(a);
			indices.push_back(a + n);
			indices.push_back(a + 1);
			indices.push_back(a + 1);
			indices.push_back(a + n);
			indices.push_back(a + n + 1);
		}
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = vertices;
	arrays[Mesh::ARRAY_NORMAL] = normals;
	arrays[Mesh::ARRAY_TEX_UV] = uvs;
	arrays[Mesh::ARRAY_INDEX] = indices;
	return arrays;
}

// Open edges (used by one triangle) of a triangle list on the grid that are
// not along the grid's outer border, matched by position. A crack, where two
// neighbouring clusters disagree on their shared border, shows up here.
inline int crack_edges(const PackedVector3Array &p_vertices, const PackedInt32Array &p_indices, float p_size) {
	HashMap<String, int> uses;
	HashMap<String, Pair<Vector3, Vector3>> ends;
	for (int t = 0; t + 2 < p_indices.size(); t += 3) {
		for (int e = 0; e < 3; e++) {
			const Vector3 a = p_vertices[p_indices[t + e]];
			const Vector3 b = p_vertices[p_indices[t + (e + 1) % 3]];
			const String sa = String(a);
			const String sb = String(b);
			const String key = sa < sb ? sa + "|" + sb : sb + "|" + sa;
			uses[key] = uses.has(key) ? uses[key] + 1 : 1;
			ends[key] = Pair<Vector3, Vector3>(a, b);
		}
	}
	int cracks = 0;
	for (const KeyValue<String, int> &kv : uses) {
		if (kv.value != 1) {
			continue;
		}
		const Vector3 a = ends[kv.key].first;
		const Vector3 b = ends[kv.key].second;
		// Allowed: both ends on the same side of the grid (the simplifier may
		// shorten the outer border, but must keep it on the border).
		const bool same_side = (Math::is_zero_approx(a.x) && Math::is_zero_approx(b.x)) ||
				(Math::is_equal_approx(a.x, p_size) && Math::is_equal_approx(b.x, p_size)) ||
				(Math::is_zero_approx(a.z) && Math::is_zero_approx(b.z)) ||
				(Math::is_equal_approx(a.z, p_size) && Math::is_equal_approx(b.z, p_size));
		if (!same_side) {
			cracks++;
		}
	}
	return cracks;
}

TEST_CASE("[VirtualGeometry] Builder makes a cluster DAG that halves each level") {
	const Array arrays = make_grid_arrays(96);
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	const PackedInt32Array indices = arrays[Mesh::ARRAY_INDEX];
	LocalVector<uint32_t> idx;
	for (int i : indices) {
		idx.push_back(i);
	}

	VirtualGeometryBuilder::Result result;
	REQUIRE(VirtualGeometryBuilder::build(vertices.ptr(), vertices.size(), nullptr, nullptr, idx.ptr(), idx.size(), VirtualGeometryBuilder::Settings(), result));

	CHECK(result.source_triangles == 96 * 96 * 2);
	uint32_t level0 = 0;
	for (const VirtualGeometryBuilder::Cluster &c : result.clusters) {
		CHECK(c.index_count % 3 == 0);
		CHECK(c.index_count / 3 <= 128);
		if (c.level == 0) {
			level0 += c.index_count / 3;
		}
	}
	CHECK_MESSAGE(level0 == result.source_triangles, "Level 0 holds every source triangle exactly once.");
	CHECK_MESSAGE(result.level_count >= 4, "18,432 triangles take several halvings to reach the roots.");
	CHECK_MESSAGE(result.root_triangles * 8 < result.source_triangles, "The coarsest cut is a small fraction of the source.");
}

TEST_CASE("[VirtualGeometry] Errors and spheres grow from child to parent") {
	const Array arrays = make_grid_arrays(64);
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	const PackedInt32Array indices = arrays[Mesh::ARRAY_INDEX];
	LocalVector<uint32_t> idx;
	for (int i : indices) {
		idx.push_back(i);
	}
	VirtualGeometryBuilder::Result result;
	REQUIRE(VirtualGeometryBuilder::build(vertices.ptr(), vertices.size(), nullptr, nullptr, idx.ptr(), idx.size(), VirtualGeometryBuilder::Settings(), result));

	int checked = 0;
	bool monotonic = true;
	for (const VirtualGeometryBuilder::Cluster &c : result.clusters) {
		if (c.level == 0) {
			monotonic = monotonic && c.self.error == 0.0f;
		}
		if (c.parent.error == FLT_MAX) {
			continue;
		}
		checked++;
		monotonic = monotonic && c.parent.error >= c.self.error;
		// The parent sphere contains the child's (with float slack).
		const float reach = c.self.center.distance_to(c.parent.center) + c.self.radius;
		monotonic = monotonic && reach <= c.parent.radius * 1.001f + 1e-4f;
	}
	CHECK(checked > 0);
	CHECK_MESSAGE(monotonic, "Every parent's error and sphere cover its children's, which keeps cuts crack-free.");
}

TEST_CASE("[VirtualGeometry] Every cut is watertight and detail falls with distance") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	const Array arrays = make_grid_arrays(96);
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	CHECK(crack_edges(vertices, arrays[Mesh::ARRAY_INDEX], 10.0f) == 0);

	CHECK(vm->get_source_triangle_count() == 96 * 96 * 2);
	CHECK(vm->get_level_count() >= 4);

	// 1080p, 60 degree vertical fov: 0.5 * 1080 / tan(30 deg).
	const float ppu = 0.5f * 1080.0f / Math::tan(Math::deg_to_rad(30.0f));
	const Vector3 positions[] = {
		Vector3(0.5f, 0.5f, 0.5f), // Close to one corner: mixed levels across the grid.
		Vector3(5.0f, 3.0f, 5.0f),
		Vector3(5.0f, 40.0f, 5.0f),
		Vector3(30.0f, 5.0f, -20.0f),
	};
	for (const Vector3 &p : positions) {
		const PackedInt32Array cut = vm->get_cut_indices(p, ppu, 1.0f);
		CHECK(cut.size() % 3 == 0);
		CHECK(cut.size() / 3 <= vm->get_source_triangle_count());
		const int cracks = crack_edges(vertices, cut, 10.0f);
		CHECK_MESSAGE(cracks == 0, vformat("The cut from %s has no open edge inside the grid (no cracks); found %d.", String(p), cracks));
	}

	// Farther away, fewer triangles; touching the mesh with a tight error, all of them.
	const int near = vm->get_cut_triangle_count(Vector3(5, 0.5f, 5), ppu * 100.0f, 0.01f);
	const int mid = vm->get_cut_triangle_count(Vector3(5, 20, 5), ppu, 1.0f);
	const int far = vm->get_cut_triangle_count(Vector3(5, 2000, 5), ppu, 1.0f);
	CHECK(near == vm->get_source_triangle_count());
	CHECK(mid < near);
	CHECK(far <= mid);
	CHECK(far == vm->get_root_triangle_count());
	// A looser error allows a coarser cut.
	CHECK(vm->get_cut_triangle_count(Vector3(5, 20, 5), ppu, 8.0f) <= mid);
}

// A grid of p_cells squares a side, cut into small pages.
struct PagedGrid {
	Array arrays;
	Ref<VirtualMesh> mesh;
	VirtualGeometryPages pages;

	explicit PagedGrid(int p_cells) {
		arrays = make_grid_arrays(p_cells);
		mesh.instantiate();
		REQUIRE(mesh->create_from_arrays(arrays) == OK);
		REQUIRE(pages.build_layout(mesh->get_cluster_lod(), mesh->get_cluster_ranges(), mesh->get_cluster_indices(), mesh->get_vertex_count(), 512));
	}
};

TEST_CASE("[VirtualGeometry] Pages hold every cluster and whole groups") {
	const PagedGrid grid(96);
	const VirtualGeometryPages &pages = grid.pages;
	REQUIRE(pages.page_count > 20);
	CHECK(pages.root_page_count == 1);
	CHECK(pages.page_vertices <= 65536);

	const PackedInt32Array ranges = grid.mesh->get_cluster_ranges();
	const PackedInt32Array indices = grid.mesh->get_cluster_indices();
	const PackedFloat32Array lod = grid.mesh->get_cluster_lod();
	bool same_triangles = true;
	bool whole_groups = true;
	bool children_match = true;
	HashMap<String, uint32_t> page_of_group;
	auto key = [&](int p_cluster, int p_from) { return String::num_uint64(hash_murmur3_buffer(&lod[p_cluster * VirtualMesh::LOD_STRIDE + p_from], 5 * sizeof(float))); };
	for (int c = 0; c < grid.mesh->get_cluster_count(); c++) {
		const uint32_t page = pages.cluster_pages[c].page;
		for (int i = 0; i < ranges[c * 3 + 1]; i++) {
			const uint32_t local = pages.indices[page * pages.page_indices + pages.cluster_ranges[c * 3] + i];
			same_triangles = same_triangles && pages.source_vertices[page * pages.page_vertices + local] == uint32_t(indices[ranges[c * 3] + i]);
		}
		if (lod[c * VirtualMesh::LOD_STRIDE + 9] < FLT_MAX) {
			const String group = key(c, 5);
			whole_groups = whole_groups && (!page_of_group.has(group) || page_of_group[group] == page);
			page_of_group[group] = page;
		}
	}
	for (int c = 0; c < grid.mesh->get_cluster_count(); c++) {
		const uint32_t child_page = pages.cluster_pages[c].child_page;
		if (ranges[c * 3 + 2] == 0) {
			children_match = children_match && child_page == VirtualGeometryPages::NO_PAGE;
			continue;
		}
		children_match = children_match && child_page == page_of_group[key(c, 0)];
		bool needed = false;
		for (uint32_t n = pages.needs_offset[child_page]; n < pages.needs_offset[child_page + 1]; n++) {
			needed = needed || pages.needs[n] == pages.cluster_pages[c].page;
		}
		children_match = children_match && needed;
	}
	CHECK_MESSAGE(same_triangles, "Every cluster has its own triangles, in order.");
	CHECK_MESSAGE(whole_groups, "No group is split over pages.");
	CHECK_MESSAGE(children_match, "Every cluster knows, and is needed by, the page it stands in for.");
}

TEST_CASE("[VirtualGeometry] Pages merge equal vertices") {
	Array arrays = make_grid_arrays(64);
	Ref<VirtualMesh> mesh;
	mesh.instantiate();
	REQUIRE(mesh->create_from_arrays(arrays) == OK);
	// The same clusters, but no two corners share a vertex.
	const PackedInt32Array cluster_indices = mesh->get_cluster_indices();
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	PackedVector3Array split_vertices;
	PackedInt32Array split_indices;
	for (int i = 0; i < cluster_indices.size(); i++) {
		split_vertices.push_back(vertices[cluster_indices[i]]);
		split_indices.push_back(i);
	}
	Array shared_arrays;
	shared_arrays.resize(Mesh::ARRAY_MAX);
	shared_arrays[Mesh::ARRAY_VERTEX] = vertices;
	Array split_arrays;
	split_arrays.resize(Mesh::ARRAY_MAX);
	split_arrays[Mesh::ARRAY_VERTEX] = split_vertices;

	VirtualGeometryPages shared;
	VirtualGeometryPages split;
	REQUIRE(shared.build(shared_arrays, vertices.size(), mesh->get_cluster_lod(), mesh->get_cluster_ranges(), cluster_indices));
	REQUIRE(split.build(split_arrays, split_vertices.size(), mesh->get_cluster_lod(), mesh->get_cluster_ranges(), split_indices));
	REQUIRE(split.page_count == shared.page_count);
	REQUIRE(split.get_page_size() == shared.get_page_size());
	bool same = true;
	for (uint32_t i = 0; i < shared.page_count; i++) {
		const uint8_t *a = shared.get_page(i);
		const uint8_t *b = split.get_page(i);
		const uint32_t vertices_size = shared.page_vertices * shared.get_vertex_size();
		const uint16_t *a_indices = reinterpret_cast<const uint16_t *>(a + vertices_size);
		const uint16_t *b_indices = reinterpret_cast<const uint16_t *>(b + vertices_size);
		for (uint32_t k = 0; k < shared.page_indices; k++) {
			same = same && a_indices[k] == b_indices[k];
			same = same && memcmp(a + a_indices[k] * shared.position_stride, b + b_indices[k] * split.position_stride, shared.position_stride) == 0;
		}
	}
	CHECK(same);
}

TEST_CASE("[VirtualGeometry] Any set of loaded pages gives a cut without cracks") {
	const PagedGrid grid(64);
	const VirtualGeometryPages &pages = grid.pages;
	const PackedFloat32Array lod = grid.mesh->get_cluster_lod();
	const PackedInt32Array ranges = grid.mesh->get_cluster_ranges();
	const PackedInt32Array indices = grid.mesh->get_cluster_indices();
	const PackedVector3Array vertices = grid.arrays[Mesh::ARRAY_VERTEX];

	VirtualGeometryResidency residency;
	residency.setup(pages.page_count, pages.root_page_count, pages.page_count / 2, pages.needs, pages.needs_offset);
	RandomPCG random(5);
	LocalVector<uint32_t> priorities;
	priorities.resize(pages.page_count);
	LocalVector<uint32_t> dropped;
	LocalVector<VirtualGeometryResidency::Load> loaded;
	uint32_t total_dropped = 0;
	uint32_t sizes_seen = 0;
	uint32_t last_size = 0;
	for (int step = 0; step < 24; step++) {
		if (step > 0) {
			for (uint32_t &priority : priorities) {
				priority = random.rand() % 3 == 0 ? random.rand() % 1000 : 0;
			}
			residency.update(priorities.ptr(), 5, dropped, loaded);
			total_dropped += dropped.size();
		}
		// The rules of virtual_geometry_cull.glsl, with no error allowed: the finest cut there is.
		PackedInt32Array cut;
		for (int c = 0; c < grid.mesh->get_cluster_count(); c++) {
			const VirtualGeometryPages::ClusterPage &cp = pages.cluster_pages[c];
			const bool stands_in = cp.child_page != VirtualGeometryPages::NO_PAGE && !residency.is_loaded(cp.child_page);
			const float self_error = stands_in ? 0.0f : lod[c * VirtualMesh::LOD_STRIDE + 4];
			const float parent_error = residency.is_loaded(cp.page) ? lod[c * VirtualMesh::LOD_STRIDE + 9] : 0.0f;
			if (self_error <= 0.0f && parent_error > 0.0f) {
				cut.append_array(indices.slice(ranges[c * 3], ranges[c * 3] + ranges[c * 3 + 1]));
			}
		}
		CHECK(crack_edges(vertices, cut, 10.0f) == 0);
		sizes_seen += uint32_t(cut.size()) != last_size;
		last_size = cut.size();
		// No cracks and the right area: nothing is missing or drawn twice.
		double area = 0.0;
		for (int i = 0; i < cut.size(); i += 3) {
			const Vector3 a = vertices[cut[i]];
			const Vector3 b = vertices[cut[i + 1]] - a;
			const Vector3 d = vertices[cut[i + 2]] - a;
			area += (b.z * d.x - b.x * d.z) * 0.5;
		}
		CHECK(Math::abs(area - 100.0) < 0.01);
	}
	CHECK(total_dropped > 0);
	CHECK(sizes_seen > 10);
}

TEST_CASE("[VirtualGeometry] Pages are loaded after those they need, and settle") {
	const PagedGrid grid(96);
	const VirtualGeometryPages &pages = grid.pages;
	uint32_t slot_count = pages.page_count / 3;
	VirtualGeometryResidency residency;
	residency.setup(pages.page_count, pages.root_page_count, slot_count, pages.needs, pages.needs_offset);
	LocalVector<uint32_t> priorities;
	priorities.resize(pages.page_count);
	LocalVector<uint32_t> dropped;
	LocalVector<VirtualGeometryResidency::Load> loaded;
	RandomPCG random(11);

	auto consistent = [&]() {
		HashSet<uint32_t> slots;
		uint32_t count = 0;
		for (uint32_t i = 0; i < pages.page_count; i++) {
			if (!residency.is_loaded(i)) {
				if (i < pages.root_page_count) {
					return false;
				}
				continue;
			}
			count++;
			slots.insert(residency.get_slot(i));
			if (residency.get_slot(i) >= slot_count) {
				return false;
			}
			for (uint32_t n = pages.needs_offset[i]; n < pages.needs_offset[i + 1]; n++) {
				if (!residency.is_loaded(pages.needs[n])) {
					return false;
				}
			}
		}
		return slots.size() == count && count == residency.get_loaded_count();
	};

	bool always_consistent = true;
	bool never_too_many = true;
	for (int step = 0; step < 300; step++) {
		for (uint32_t &priority : priorities) {
			priority = random.rand() % 4 == 0 ? random.rand() % 1000 : 0;
		}
		residency.update(priorities.ptr(), 3, dropped, loaded);
		always_consistent = always_consistent && consistent();
		never_too_many = never_too_many && loaded.size() <= 3;
	}
	CHECK(always_consistent);
	CHECK(never_too_many);

	// Loads that failed leave no trace.
	for (int step = 0; step < 50; step++) {
		for (uint32_t &priority : priorities) {
			priority = random.rand() % 4 == 0 ? random.rand() % 1000 : 0;
		}
		residency.update(priorities.ptr(), 3, dropped, loaded);
		residency.cancel(loaded);
		always_consistent = always_consistent && consistent();
	}
	CHECK(always_consistent);

	// Slots that come and go don't mix up the pages.
	const uint32_t third = slot_count;
	LocalVector<VirtualGeometryResidency::Move> moved;
	uint32_t total_moved = 0;
	for (int step = 0; step < 300; step++) {
		for (uint32_t &priority : priorities) {
			priority = random.rand() % 4 == 0 ? random.rand() % 1000 : 0;
		}
		residency.update(priorities.ptr(), 3, dropped, loaded);
		const uint32_t count = pages.root_page_count + random.rand() % (pages.page_count - pages.root_page_count);
		if (count > slot_count) {
			residency.add_slots(count - slot_count);
		} else if (count < slot_count) {
			LocalVector<uint32_t> before;
			for (uint32_t i = 0; i < pages.page_count; i++) {
				before.push_back(residency.is_loaded(i) ? residency.get_slot(i) : pages.page_count);
			}
			residency.remove_slots(slot_count - count, dropped, moved);
			for (uint32_t page : dropped) {
				always_consistent = always_consistent && !residency.is_loaded(page) && before[page] < pages.page_count;
				before[page] = pages.page_count;
			}
			for (const VirtualGeometryResidency::Move &move : moved) {
				always_consistent = always_consistent && before[move.page] == move.from && residency.get_slot(move.page) == move.to;
				before[move.page] = move.to;
			}
			total_moved += moved.size();
			for (uint32_t i = 0; i < pages.page_count; i++) {
				always_consistent = always_consistent && before[i] == (residency.is_loaded(i) ? residency.get_slot(i) : pages.page_count);
			}
		}
		slot_count = count;
		always_consistent = always_consistent && consistent();
	}
	CHECK(always_consistent);
	CHECK(total_moved > 0);
	if (slot_count > third) {
		residency.remove_slots(slot_count - third, dropped, moved);
	} else {
		residency.add_slots(third - slot_count);
	}
	slot_count = third;
	CHECK(consistent());

	// Wanting the same pages again and again ends with nothing left to do.
	for (uint32_t step = 0; step < pages.page_count; step++) {
		residency.update(priorities.ptr(), 3, dropped, loaded);
	}
	CHECK(loaded.is_empty());
	CHECK(dropped.is_empty());

	// Pages nobody wants stay while there is room, and make way for one that is wanted.
	for (uint32_t &priority : priorities) {
		priority = 0;
	}
	residency.update(priorities.ptr(), 3, dropped, loaded);
	CHECK(dropped.is_empty());
	const uint32_t last = pages.page_count - 1;
	priorities[last] = 1;
	for (int step = 0; step < 20; step++) {
		residency.update(priorities.ptr(), 3, dropped, loaded);
	}
	CHECK(residency.is_loaded(last));
	CHECK(consistent());

	// With more slots everything fits, and nothing that was loaded moves.
	for (uint32_t &priority : priorities) {
		priority = 1;
	}
	LocalVector<uint32_t> levels;
	residency.count_wanted(priorities.ptr(), levels);
	CHECK(levels[0] == pages.page_count - pages.root_page_count);
	const uint32_t last_slot = residency.get_slot(last);
	residency.add_slots(pages.page_count - slot_count);
	residency.update(priorities.ptr(), pages.page_count, dropped, loaded);
	CHECK(dropped.is_empty());
	CHECK(residency.get_loaded_count() == pages.page_count);
	CHECK(residency.get_slot(last) == last_slot);
	HashSet<uint32_t> slots;
	for (uint32_t i = 0; i < pages.page_count; i++) {
		slots.insert(residency.get_slot(i));
	}
	CHECK(slots.size() == pages.page_count);
}

TEST_CASE("[VirtualGeometry] The memory budget goes to the pages that matter most") {
	auto make = [](uint32_t p_page_size, uint32_t p_max_slots) {
		VirtualGeometryBudget::Consumer consumer;
		consumer.page_size = p_page_size;
		consumer.min_slots = 4;
		consumer.max_slots = p_max_slots;
		consumer.always_loaded = 2;
		return consumer;
	};
	LocalVector<uint32_t> wanted[3];
	for (LocalVector<uint32_t> &levels : wanted) {
		levels.resize_initialized(VirtualGeometryBudget::LEVEL_COUNT);
	}
	wanted[0][50] = 40;
	wanted[0][3] = 20;
	wanted[1][3] = 20;
	wanted[2][60] = 50;
	LocalVector<VirtualGeometryBudget::Consumer> consumers;
	consumers.push_back(make(10, 100)); // Close by.
	consumers.push_back(make(20, 100)); // Far away.
	consumers.push_back(make(10, 100)); // Hidden.
	consumers.push_back(make(10, 10)); // With a limit of its own.

	const uint32_t of[] = { 0, 1, 3 };
	const uint32_t counts[] = { 60, 20, 50 };
	for (int i = 0; i < 3; i++) {
		consumers[of[i]].wanted = &wanted[i];
		consumers[of[i]].wanted_count = counts[i];
	}

	CHECK(VirtualGeometryBudget::share(consumers, UINT64_MAX));
	CHECK(consumers[0].slots == 62);
	CHECK(consumers[1].slots == 22);
	CHECK(consumers[2].slots == 4);
	CHECK(consumers[3].slots == 10);

	// 420 + 80 + 40 + 100 without the last level, which would take 560 more.
	CHECK_FALSE(VirtualGeometryBudget::share(consumers, 640 + 280));
	CHECK(consumers[0].slots == 52);
	CHECK(consumers[1].slots == 13);
	CHECK(consumers[2].slots == 4);
	CHECK(consumers[3].slots == 10);

	// What is always loaded is granted even if it is too much.
	CHECK_FALSE(VirtualGeometryBudget::share(consumers, 10));
	for (const VirtualGeometryBudget::Consumer &consumer : consumers) {
		CHECK(consumer.slots == 4);
	}
	bool within = true;
	uint32_t last = 0;
	for (uint64_t bytes = 200; bytes < 1300; bytes += 7) {
		VirtualGeometryBudget::share(consumers, bytes);
		uint64_t used = 0;
		for (const VirtualGeometryBudget::Consumer &consumer : consumers) {
			used += uint64_t(consumer.slots) * consumer.page_size;
		}
		within = within && used <= bytes && consumers[0].slots >= last;
		last = consumers[0].slots;
	}
	CHECK(within);
}

TEST_CASE("[VirtualGeometry] Pages in a file hold the same mesh") {
	Ref<VirtualMesh> mesh;
	mesh.instantiate();
	REQUIRE(mesh->create_from_arrays(make_grid_arrays(128)) == OK);
	const PackedInt32Array indices = mesh->get_cut_indices(Vector3(8, 4, 8), 200.0f, 1.0f);
	const PackedVector3Array vertices = mesh->get_arrays()[Mesh::ARRAY_VERTEX];
	const String path = TestUtils::get_temp_path("grid.vpages");
	REQUIRE(mesh->save_pages(path) == OK);
	{
		// A copy of a mesh that is only in the file is not empty.
		Ref<VirtualMesh> only_pages;
		only_pages.instantiate();
		only_pages->set_pages_resource(mesh->get_pages_resource());
		REQUIRE_FALSE(only_pages->is_in_memory());
		const Ref<VirtualMesh> copy = only_pages->duplicate();
		CHECK_FALSE(copy->is_empty());
		CHECK(copy->get_cluster_count() == mesh->get_cluster_count());
	}
	CHECK(mesh->is_in_memory());

	// The resource itself is saved without the clusters.
	const String mesh_path = TestUtils::get_temp_path("grid.res");
	REQUIRE(ResourceSaver::save(mesh, mesh_path) == OK);
	const Ref<VirtualMesh> loaded = ResourceLoader::load(mesh_path, "", ResourceFormatLoader::CACHE_MODE_IGNORE);
	REQUIRE(loaded.is_valid());
	CHECK_FALSE(loaded->is_in_memory());
	CHECK(FileAccess::get_size(mesh_path) < 4096);
	CHECK(loaded->get_cluster_count() == mesh->get_cluster_count());
	CHECK(loaded->get_source_triangle_count() == mesh->get_source_triangle_count());

	const Ref<VirtualGeometryPages> in_memory = mesh->get_pages();
	const Ref<VirtualGeometryPages> in_file = loaded->get_pages();
	REQUIRE(in_file.is_valid());
	REQUIRE(in_file->page_count == in_memory->page_count);
	REQUIRE(in_file->page_count > in_file->root_page_count);
	CHECK(in_file->is_in_file());
	CHECK(in_file->get_page(0) != nullptr);
	CHECK(in_file->get_page(in_file->root_page_count) == nullptr); // Not read yet.
	LocalVector<uint32_t> numbers;
	for (uint32_t i = in_file->page_count; i > 0; i--) {
		numbers.push_back(i - 1);
	}
	const uint32_t page_size = in_file->get_page_size();
	LocalVector<uint8_t> bytes;
	bytes.resize(in_file->page_count * page_size);
	REQUIRE(in_file->read_pages(numbers, bytes.ptr()) == OK);
	bool same = true;
	for (uint32_t i = 0; i < numbers.size(); i++) {
		same = same && memcmp(&bytes[i * page_size], in_memory->get_page(numbers[i]), page_size) == 0;
	}
	CHECK(same);

	// What asks for the whole mesh gets the same triangles.
	const PackedInt32Array loaded_indices = loaded->get_cut_indices(Vector3(8, 4, 8), 200.0f, 1.0f);
	const PackedVector3Array loaded_vertices = loaded->get_arrays()[Mesh::ARRAY_VERTEX];
	REQUIRE(loaded_indices.size() == indices.size());
	CHECK(loaded_vertices.size() == loaded->get_vertex_count());
	same = true;
	for (int i = 0; i < indices.size(); i++) {
		same = same && loaded_vertices[loaded_indices[i]] == vertices[indices[i]];
	}
	CHECK(same);

	// Other clusters don't belong to the file.
	REQUIRE(mesh->create_from_arrays(make_grid_arrays(32)) == OK);
	CHECK(mesh->get_pages_resource().is_null());

	// A file that was replaced is not mixed with the old one.
	Ref<VirtualMesh> other;
	other.instantiate();
	REQUIRE(other->create_from_arrays(make_grid_arrays(64)) == OK);
	REQUIRE(other->save_pages(path) == OK);
	CHECK(in_file->read_pages(numbers, bytes.ptr()) != OK);
	CHECK(in_file->is_file_replaced());
	// What was loaded from the path before goes on with the new file.
	REQUIRE(loaded->get_pages().is_valid());
	CHECK_FALSE(loaded->get_pages()->is_file_replaced());
	CHECK(loaded->get_cluster_count() == other->get_cluster_count());

	const Ref<VirtualMesh> copy = loaded->duplicate_deep(RESOURCE_DEEP_DUPLICATE_ALL);
	CHECK(copy->get_cluster_count() == loaded->get_cluster_count());

	// Neither are broken files opened.
	const PackedByteArray good = FileAccess::get_file_as_bytes(path);
	const String broken_path = TestUtils::get_temp_path("broken.vpages");
	ERR_PRINT_OFF;
	for (int size : { 0, 40, 80, 1000, int(good.size()) / 4 }) {
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(good.ptr(), size);
		f.unref();
		Ref<VirtualGeometryPages> broken;
		broken.instantiate();
		CHECK(broken->open(broken_path) != OK);
		CHECK(broken->page_count == 0);
	}
	// Strides that don't belong to the format would overrun the decoder.
	for (int at : { 48, 52, 56 }) {
		PackedByteArray wrong = good;
		wrong.write[at + 1] = 2;
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(wrong);
		f.unref();
		Ref<VirtualGeometryPages> broken;
		broken.instantiate();
		CHECK(broken->open(broken_path) == ERR_FILE_CORRUPT);
	}
	CHECK_FALSE(VirtualGeometryPages::is_file_current(broken_path + ".missing"));
	CHECK(VirtualGeometryPages::is_file_current(path));
	PackedByteArray older = good;
	older.write[4] = VirtualGeometryPages::FILE_VERSION - 1;
	{
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(older);
	}
	CHECK_FALSE(VirtualGeometryPages::is_file_current(broken_path));
	// Opens, as only a page that is read later is broken.
	PackedByteArray torn = good;
	memset(torn.ptrw() + torn.size() - 256, 0xff, 256);
	{
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(torn);
	}
	const Ref<VirtualMeshPages> torn_pages = ResourceLoader::load(broken_path, "", ResourceFormatLoader::CACHE_MODE_IGNORE);
	REQUIRE(torn_pages.is_valid());
	Ref<VirtualMesh> torn_mesh;
	torn_mesh.instantiate();
	torn_mesh->set_pages_resource(torn_pages);
	CHECK(torn_mesh->get_cluster_count() > 0);
	CHECK(torn_mesh->get_arrays().is_empty());
	CHECK(torn_mesh->get_cut_indices(Vector3(8, 4, 8), 200.0f, 1.0f).is_empty());
	RandomPCG random(7);
	for (int i = 0; i < 300; i++) {
		PackedByteArray bad = good;
		bad.write[random.rand() % (i < 150 ? 80 : 4000)] = random.rand();
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(bad.ptr(), bad.size());
		f.unref();
		Ref<VirtualGeometryPages> broken;
		broken.instantiate();
		broken->open(broken_path); // Must not crash; not every change can be noticed.
	}
	// Nor must reading a page that was changed.
	for (int i = 0; i < 300; i++) {
		PackedByteArray bad = good;
		for (int k = 0; k < 4; k++) {
			bad.write[good.size() / 4 + random.rand() % (good.size() * 3 / 4)] = random.rand();
		}
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(bad.ptr(), bad.size());
		f.unref();
		Ref<VirtualGeometryPages> broken;
		broken.instantiate();
		if (broken->open(broken_path) == OK) {
			LocalVector<uint32_t> all;
			for (uint32_t page = 0; page < broken->page_count; page++) {
				all.push_back(page);
			}
			bytes.resize(broken->page_count * broken->get_page_size());
			broken->read_pages(all, bytes.ptr());
		}
	}
	ERR_PRINT_ON;
}

TEST_CASE("[VirtualGeometry] Bad input is refused") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	Array arrays = make_grid_arrays(4);
	PackedInt32Array indices = arrays[Mesh::ARRAY_INDEX];
	indices.push_back(0); // No longer a multiple of 3.
	arrays[Mesh::ARRAY_INDEX] = indices;
	ERR_PRINT_OFF;
	CHECK(vm->create_from_arrays(arrays) != OK);
	CHECK(vm->create_from_arrays(Array()) != OK);
	ERR_PRINT_ON;
	CHECK(vm->is_empty());
}

TEST_CASE("[VirtualGeometry] Meshes over 65,536 vertices use 32-bit indices") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	// 261 x 261 = 68,121 vertices: past the 16-bit index range.
	const Array arrays = make_grid_arrays(260);
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	REQUIRE(vm->get_vertex_count() > (1 << 16));
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];

	const float ppu = 0.5f * 1080.0f / Math::tan(Math::deg_to_rad(30.0f));
	const Vector3 near_corner(9.8f, 0.4f, 9.8f); // The last rows hold the vertices past 65,535.
	LocalVector<uint32_t> clusters;
	VirtualMesh::CameraState camera;
	camera.position = near_corner;
	camera.pixels_per_unit = ppu;
	const uint32_t triangles = vm->select_clusters(camera, clusters);
	Vector<uint8_t> bytes;
	vm->write_cut_indices(clusters, false, bytes);
	REQUIRE(bytes.size() == int(triangles * 3 * sizeof(uint32_t)));

	const uint32_t *idx = reinterpret_cast<const uint32_t *>(bytes.ptr());
	uint32_t largest = 0;
	bool in_range = true;
	for (uint32_t i = 0; i < triangles * 3; i++) {
		largest = MAX(largest, idx[i]);
		in_range = in_range && idx[i] < uint32_t(vertices.size());
	}
	CHECK(in_range);
	CHECK_MESSAGE(largest > 0xFFFF, "The cut near the far corner reaches vertices a 16-bit buffer can't address.");
	CHECK(crack_edges(vertices, vm->get_cut_indices(near_corner, ppu, 1.0f), 10.0f) == 0);
}

// The grid split down the middle into two halves that share positions but
// not vertices along the split, as an unwrapped UV seam or a hard edge does.
inline Array make_seam_grid_arrays(int p_cells, float p_size = 10.0f) {
	const Array grid = make_grid_arrays(p_cells, p_size);
	const PackedVector3Array vertices = grid[Mesh::ARRAY_VERTEX];
	const PackedVector3Array normals = grid[Mesh::ARRAY_NORMAL];
	const PackedVector2Array uvs = grid[Mesh::ARRAY_TEX_UV];
	PackedInt32Array indices = grid[Mesh::ARRAY_INDEX];

	PackedVector3Array out_vertices = vertices;
	PackedVector3Array out_normals = normals;
	PackedVector2Array out_uvs = uvs;
	const int n = p_cells + 1;
	const int seam = p_cells / 2;
	HashMap<int, int> twin;
	for (int z = 0; z < n; z++) {
		const int v = z * n + seam;
		twin[v] = out_vertices.size();
		out_vertices.push_back(vertices[v]);
		out_normals.push_back(Vector3(1, 0, 0)); // A hard edge...
		out_uvs.push_back(uvs[v] + Vector2(0.5f, 0.0f)); // ...and a UV island break.
	}
	// Triangles right of the seam use the twins.
	for (int t = 0; t < indices.size(); t += 3) {
		float cx = 0.0f;
		for (int e = 0; e < 3; e++) {
			cx += vertices[indices[t + e]].x;
		}
		if (cx / 3.0f <= p_size * seam / p_cells) {
			continue;
		}
		for (int e = 0; e < 3; e++) {
			if (twin.has(indices[t + e])) {
				indices.set(t + e, twin[indices[t + e]]);
			}
		}
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = out_vertices;
	arrays[Mesh::ARRAY_NORMAL] = out_normals;
	arrays[Mesh::ARRAY_TEX_UV] = out_uvs;
	arrays[Mesh::ARRAY_INDEX] = indices;
	return arrays;
}

TEST_CASE("[VirtualGeometry] UV and normal seams stay closed at every cut") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	const Array arrays = make_seam_grid_arrays(96);
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	const PackedVector3Array vertices = vm->get_arrays()[Mesh::ARRAY_VERTEX];
	// Matched by position, the split source mesh is closed along the seam.
	CHECK(crack_edges(arrays[Mesh::ARRAY_VERTEX], arrays[Mesh::ARRAY_INDEX], 10.0f) == 0);

	const float ppu = 0.5f * 1080.0f / Math::tan(Math::deg_to_rad(30.0f));
	const Vector3 positions[] = {
		Vector3(5.0f, 0.5f, 5.0f), // On the seam.
		Vector3(5.0f, 3.0f, 0.0f),
		Vector3(5.0f, 40.0f, 5.0f),
		Vector3(-20.0f, 5.0f, 5.0f),
	};
	for (const Vector3 &p : positions) {
		const PackedInt32Array cut = vm->get_cut_indices(p, ppu, 1.0f);
		const int cracks = crack_edges(vertices, cut, 10.0f);
		CHECK_MESSAGE(cracks == 0, vformat("The cut from %s keeps the seam closed; found %d open edges.", String(p), cracks));
	}
	CHECK(vm->get_cut_triangle_count(Vector3(5, 2000, 5), ppu, 1.0f) == vm->get_root_triangle_count());
}

// Square leaves of p_cells squares a side, scattered in a crown of 10 units. Closed
// ones have a second side. The color tells which vertices are on a leaf's outline.
inline Array make_leaves_arrays(int p_leaves, int p_cells, bool p_closed) {
	PackedVector3Array vertices;
	PackedColorArray colors;
	PackedInt32Array indices;
	RandomPCG rng(11);
	const int n = p_cells + 1;
	for (int leaf = 0; leaf < p_leaves; leaf++) {
		const Vector3 center(rng.random(-5.0, 5.0), rng.random(-5.0, 5.0), rng.random(-5.0, 5.0));
		const Basis basis = Basis::from_euler(Vector3(rng.random(-3.0, 3.0), rng.random(-3.0, 3.0), 0.0f));
		for (int side = 0; side < (p_closed ? 2 : 1); side++) {
			const int from = vertices.size();
			for (int i = 0; i < n * n; i++) {
				const int x = i % n;
				const int z = i / n;
				const bool outline = x == 0 || z == 0 || x == p_cells || z == p_cells;
				const float height = outline ? 0.0f : (side == 0 ? 0.02f : -0.02f);
				vertices.push_back(center + basis.xform(Vector3(float(x) / p_cells - 0.5f, height, float(z) / p_cells - 0.5f) * 0.4f));
				colors.push_back(outline ? Color(1, 0, 0) : Color(0, 1, 0));
			}
			for (int z = 0; z < p_cells; z++) {
				for (int x = 0; x < p_cells; x++) {
					const int a = from + z * n + x;
					for (int offset : { 0, side == 0 ? n : 1, side == 0 ? 1 : n, 1, side == 0 ? n : n + 1, side == 0 ? n + 1 : n }) {
						indices.push_back(a + offset);
					}
				}
			}
		}
	}
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	arrays[Mesh::ARRAY_VERTEX] = vertices;
	arrays[Mesh::ARRAY_COLOR] = colors;
	arrays[Mesh::ARRAY_INDEX] = indices;
	return arrays;
}

inline double measure_area(const PackedVector3Array &p_vertices, const PackedInt32Array &p_indices) {
	double area = 0.0;
	for (int i = 0; i < p_indices.size(); i += 3) {
		area += Face3(p_vertices[p_indices[i]], p_vertices[p_indices[i + 1]], p_vertices[p_indices[i + 2]]).get_area();
	}
	return area;
}

TEST_CASE("[VirtualGeometry] Leaves keep their area when others disappear") {
	const Array arrays = make_leaves_arrays(1500, 5, false);
	const double source_area = measure_area(arrays[Mesh::ARRAY_VERTEX], arrays[Mesh::ARRAY_INDEX]);
	Ref<VirtualMesh> plain;
	plain.instantiate();
	REQUIRE(plain->create_from_arrays(arrays) == OK);
	Ref<VirtualMesh> grown;
	grown.instantiate();
	REQUIRE(grown->create_from_arrays(arrays, PackedVector3Array(), true) == OK);

	const PackedVector3Array source_vertices = arrays[Mesh::ARRAY_VERTEX];
	const Array grown_arrays = grown->get_arrays();
	const PackedVector3Array vertices = grown_arrays[Mesh::ARRAY_VERTEX];
	const PackedColorArray colors = grown_arrays[Mesh::ARRAY_COLOR];
	CHECK(plain->get_vertex_count() == source_vertices.size());
	REQUIRE(vertices.size() > source_vertices.size());
	REQUIRE(colors.size() == vertices.size());
	CHECK_MESSAGE(vertices.slice(0, source_vertices.size()) == source_vertices, "The source vertices stay as they are.");
	bool inside = true;
	for (const Vector3 &vertex : vertices) {
		inside = inside && grown->get_aabb().grow(1e-4f).has_point(vertex);
	}
	CHECK(inside);

	// Cuts of one level, and cuts with several of them.
	const float ppu = 1000.0f;
	bool coarse = false;
	for (float distance : { 0.0f, 6.0f, 20.0f, 100.0f }) {
		for (float pixels : { 1.0f, 4.0f, 16.0f, 40.0f }) {
			const Vector3 camera(0, 0, distance);
			const PackedInt32Array cut = grown->get_cut_indices(camera, ppu, pixels);
			// An open edge that isn't on an outline is a crack.
			HashMap<Pair<Vector3, Vector3>, int> uses;
			HashSet<Pair<Vector3, Vector3>> inner;
			for (int i = 0; i < cut.size(); i++) {
				const int other = i % 3 == 2 ? i - 2 : i + 1;
				Pair<Vector3, Vector3> edge(vertices[cut[i]], vertices[cut[other]]);
				if (edge.second < edge.first) {
					SWAP(edge.first, edge.second);
				}
				uses[edge]++;
				if (colors[cut[i]].r < 0.5f || colors[cut[other]].r < 0.5f) {
					inner.insert(edge);
				}
			}
			int cracks = 0;
			for (const Pair<Vector3, Vector3> &edge : inner) {
				cracks += uses[edge] == 1 ? 1 : 0;
			}
			CHECK(cracks == 0);
			if (cut.size() / 3 * 40 < grown->get_source_triangle_count() && cut.size() / 3 > grown->get_root_triangle_count()) {
				coarse = true;
				const double area = measure_area(vertices, cut) / source_area;
				CHECK_MESSAGE((area > 0.85 && area < 1.05), vformat("%f of the area is left.", area));
				const double plain_area = measure_area(source_vertices, plain->get_cut_indices(camera, ppu, pixels)) / source_area;
				CHECK(plain_area < 0.7);
			}
		}
	}
	CHECK(coarse);

	// Every page takes the vertices it needs, as from any other mesh.
	VirtualGeometryPages pages;
	CHECK(pages.build_layout(grown->get_cluster_lod(), grown->get_cluster_ranges(), grown->get_cluster_indices(), grown->get_vertex_count(), 512));
}

TEST_CASE("[VirtualGeometry] Solid and large surfaces don't grow") {
	for (const Array &arrays : { make_leaves_arrays(300, 5, true), make_grid_arrays(96) }) {
		Ref<VirtualMesh> plain;
		plain.instantiate();
		REQUIRE(plain->create_from_arrays(arrays) == OK);
		Ref<VirtualMesh> grown;
		grown.instantiate();
		REQUIRE(grown->create_from_arrays(arrays, PackedVector3Array(), true) == OK);
		CHECK(grown->get_vertex_count() == plain->get_vertex_count());
		CHECK(grown->get_cluster_indices() == plain->get_cluster_indices());
		CHECK(grown->get_cluster_lod() == plain->get_cluster_lod());
	}
}

TEST_CASE("[SceneTree][VirtualGeometry] VirtualMeshInstance3D follows the camera") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(make_grid_arrays(64)) == OK);

	VirtualMeshInstance3D *instance = memnew(VirtualMeshInstance3D);
	Camera3D *camera = memnew(Camera3D);
	Window *root = SceneTree::get_singleton()->get_root();
	root->add_child(instance);
	root->add_child(camera);

	instance->set_virtual_mesh(vm);
	CHECK_MESSAGE(instance->get_drawn_triangle_count() == vm->get_root_triangle_count(), "Before any camera, the root cut is drawn.");
	CHECK(instance->get_aabb().has_point(Vector3(5, 0, 5)));

	camera->set_global_position(Vector3(5, 0.3f, 5));
	instance->update_cut_for_camera(camera);
	const int near = instance->get_drawn_triangle_count();
	camera->set_global_position(Vector3(5, 300, 5));
	instance->update_cut_for_camera(camera);
	const int far = instance->get_drawn_triangle_count();
	CHECK(near > far);
	CHECK(instance->get_cut_change_count() == 2);

	// Same camera again: no upload.
	instance->update_cut_for_camera(camera);
	CHECK(instance->get_cut_change_count() == 2);

	// A frozen cut ignores the camera.
	instance->set_freeze_cut(true);
	camera->set_global_position(Vector3(5, 0.3f, 5));
	instance->update_cut_for_camera(camera);
	CHECK(instance->get_drawn_triangle_count() == far);

	// Scaling the instance up by 10 is the same as moving the camera 10 times closer.
	instance->set_freeze_cut(false);
	camera->set_global_position(Vector3(50, 3000, 50));
	instance->set_scale(Vector3(10, 10, 10));
	instance->update_cut_for_camera(camera);
	CHECK(instance->get_drawn_triangle_count() == far);

	memdelete(camera);
	memdelete(instance);
}

// The grid with bones along x that blend over half of the distance between two.
inline Array make_skinned_grid_arrays(int p_cells, int p_bones) {
	Array arrays = make_grid_arrays(p_cells);
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	PackedInt32Array bones;
	PackedFloat32Array weights;
	for (const Vector3 &v : vertices) {
		const float at = v.x / 10.0f * p_bones - 0.5f;
		const int bone = CLAMP(int(Math::floor(at)), 0, p_bones - 2);
		const float weight = Math::smoothstep(0.25f, 0.75f, at - bone);
		bones.append_array({ bone, bone + 1, 0, 0 });
		weights.append_array({ 1.0f - weight, weight, 0.0f, 0.0f });
	}
	arrays[Mesh::ARRAY_BONES] = bones;
	arrays[Mesh::ARRAY_WEIGHTS] = weights;
	return arrays;
}

// Each bone turned by p_angle around z from the one before.
inline VirtualMesh::Pose make_grid_pose(const VirtualMesh &p_mesh, int p_bones, float p_angle) {
	VirtualMesh::Pose pose;
	Transform3D global;
	for (int i = 0; i < p_bones; i++) {
		const Vector3 joint(i * 10.0f / p_bones, 0, 0);
		if (i > 0) {
			global = global * Transform3D(Basis(), joint) * Transform3D(Basis(Vector3(0, 0, 1), p_angle), Vector3()) * Transform3D(Basis(), -joint);
		}
		pose.bones.push_back(global);
	}
	CHECK(p_mesh.measure_pose(pose));
	return pose;
}

inline PackedInt32Array posed_cut(const VirtualMesh &p_mesh, const VirtualMesh::CameraState &p_camera, const VirtualMesh::Pose *p_pose) {
	LocalVector<uint32_t> clusters;
	p_mesh.select_clusters(p_camera, clusters, p_pose);
	Vector<uint8_t> bytes;
	p_mesh.write_cut_indices(clusters, false, bytes);
	PackedInt32Array indices;
	indices.resize(bytes.size() / sizeof(int32_t));
	memcpy(indices.ptrw(), bytes.ptr(), bytes.size());
	return indices;
}

TEST_CASE("[VirtualGeometry] Skinned meshes have no cracks and small errors in any pose") {
	constexpr int BONES = 4;
	const Array arrays = make_skinned_grid_arrays(64, BONES);
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	const PackedInt32Array bones = arrays[Mesh::ARRAY_BONES];
	const PackedFloat32Array weights = arrays[Mesh::ARRAY_WEIGHTS];
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	REQUIRE(vm->is_skinned());
	CHECK(vm->get_bone_pairs().size() >= (BONES - 1) * VirtualMesh::PAIR_STRIDE); // Large triangles can add some.

	// No cracks and the right area in the bind pose: nothing is missing or drawn twice.
	auto check_whole = [&](const PackedInt32Array &p_cut) {
		CHECK(crack_edges(vertices, p_cut, 10.0f) == 0);
		double area = 0.0;
		for (int i = 0; i < p_cut.size(); i += 3) {
			const Vector3 a = vertices[p_cut[i]];
			const Vector3 b = vertices[p_cut[i + 1]] - a;
			const Vector3 d = vertices[p_cut[i + 2]] - a;
			area += (b.z * d.x - b.x * d.z) * 0.5;
		}
		CHECK(Math::abs(area - 100.0) < 0.01);
	};
	// Not even in poses that no skeleton has.
	RandomPCG random(7);
	HashSet<int> sizes;
	for (int i = 0; i < 60; i++) {
		VirtualMesh::Pose pose;
		for (int b = 0; b < BONES; b++) {
			const Vector3 axis = Vector3(random.randfn(0.0, 1.0), random.randfn(0.0, 1.0), random.randfn(0.0, 1.0)).normalized();
			const Vector3 scale(random.randf() * 2.0f, i % 5 == 0 ? 0.0f : random.randf() * 3.0f, 1.0f);
			const Basis basis = Basis(axis, random.randf() * 3.0f) * Basis::from_scale(scale) * Basis(Vector3(0, 1, 0), random.randf());
			pose.bones.push_back(Transform3D(basis, Vector3(random.randf(), random.randf(), random.randf()) * 4.0f));
		}
		REQUIRE(vm->measure_pose(pose));
		VirtualMesh::CameraState camera;
		camera.pixels_per_unit = 0.1f * Math::pow(2.0f, float(i % 15));
		camera.position = Vector3(random.randf() * 10.0f, random.randf() * 10.0f, random.randf() * 10.0f);
		const PackedInt32Array cut = posed_cut(**vm, camera, &pose);
		check_whole(cut);
		sizes.insert(cut.size());
	}
	CHECK(sizes.size() > 10);

	int previous = 0;
	for (float angle : { 0.0f, 0.4f, 1.2f }) {
		const VirtualMesh::Pose pose = make_grid_pose(**vm, BONES, angle);
		PackedVector3Array posed;
		for (int i = 0; i < vertices.size(); i++) {
			Vector3 position;
			for (int k = 0; k < 4; k++) {
				position += pose.bones[bones[i * 4 + k]].xform(vertices[i]) * weights[i * 4 + k];
			}
			posed.push_back(position);
		}
		VirtualMesh::CameraState camera;
		camera.pixels_per_unit = 900.0f;
		for (const Vector3 &position : { Vector3(9, 1, 5), Vector3(0, 0.5f, 0), Vector3(2, 20, -5), Vector3(-60, 40, 5) }) {
			camera.position = position;
			check_whole(posed_cut(**vm, camera, &pose));
		}
		// The same error everywhere: is it kept?
		camera.orthogonal = true;
		camera.pixels_per_unit = 1.0f;
		camera.error_pixels = 0.16f;
		auto largest_error = [&](const PackedInt32Array &p_cut) {
			float largest = 0.0f;
			for (const Vector3 &position : posed) {
				float nearest = FLT_MAX;
				for (int t = 0; t < p_cut.size(); t += 3) {
					nearest = MIN(nearest, float(Face3(posed[p_cut[t]], posed[p_cut[t + 1]], posed[p_cut[t + 2]]).get_closest_point_to(position).distance_to(position)));
				}
				largest = MAX(largest, nearest);
			}
			return largest;
		};
		const PackedInt32Array cut = posed_cut(**vm, camera, &pose);
		CHECK(cut.size() < vm->get_source_triangle_count() * 3 / 4 * 3);
		CHECK(cut.size() > previous);
		previous = cut.size();
		CHECK(largest_error(cut) < camera.error_pixels);
		if (angle > 1.0f) {
			CHECK_MESSAGE(largest_error(posed_cut(**vm, camera, nullptr)) > camera.error_pixels, "The cut has to know the pose.");
		}
	}

	// Bones that lengthen the mesh enlarge its errors.
	VirtualMesh::Pose large;
	for (int i = 0; i < BONES; i++) {
		large.bones.push_back(Transform3D(Basis::from_scale(Vector3(1, 5, 1))));
	}
	REQUIRE(vm->measure_pose(large));
	CHECK(large.stretch[0] == doctest::Approx(5.0f));
	CHECK(large.spread[0] == doctest::Approx(0.0f));
	for (int i = 0; i < BONES; i++) {
		const Basis turned(Vector3(1, i, 2).normalized(), 0.7f);
		large.bones[i].basis = turned * Basis::from_scale(Vector3(0.5f, 1, 3)) * turned.transposed();
	}
	REQUIRE(vm->measure_pose(large));
	CHECK(large.stretch[1] == doctest::Approx(3.0f));
	VirtualMesh::CameraState camera;
	camera.orthogonal = true;
	camera.error_pixels = 0.08f;
	const int unscaled = posed_cut(**vm, camera, nullptr).size();
	CHECK(posed_cut(**vm, camera, &large).size() > unscaled);

	// Too few bones.
	large.bones.resize(BONES - 1);
	CHECK_FALSE(vm->measure_pose(large));
}

TEST_CASE("[VirtualGeometry] Pairs of bones bound how far triangles cut the corners of a pose") {
	constexpr int BONES = 6;
	RandomPCG random(11);
	Array arrays = make_skinned_grid_arrays(64, BONES);
	SUBCASE("Two bones per vertex") {
	}
	SUBCASE("Four bones per vertex, one of them twice in places") {
		const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
		PackedInt32Array bones;
		PackedFloat32Array weights;
		for (int i = 0; i < vertices.size(); i++) {
			const float x = vertices[i].x * 0.1f;
			const float z = vertices[i].z * 0.1f;
			bones.append_array({ 0, i % 7 == 0 ? 0 : 1 + int(z * 1.99f), 3, 5 });
			weights.append_array({ (1.0f - x) * z, (1.0f - x) * (1.0f - z), x * z, x * (1.0f - z) });
		}
		arrays[Mesh::ARRAY_BONES] = bones;
		arrays[Mesh::ARRAY_WEIGHTS] = weights;
	}
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	REQUIRE(vm->is_skinned());
	const Array stored = vm->get_arrays();
	const PackedVector3Array vertices = stored[Mesh::ARRAY_VERTEX];
	const PackedInt32Array bones = stored[Mesh::ARRAY_BONES];
	const PackedFloat32Array weights = stored[Mesh::ARRAY_WEIGHTS];
	const PackedInt32Array ranges = vm->get_cluster_ranges();
	const PackedInt32Array indices = vm->get_cluster_indices();
	const PackedInt32Array skin = vm->get_cluster_skin();
	int too_small = 0;
	int shrinking = 0;
	double bound_sum = 0.0;
	double exact_sum = 0.0;
	for (int i = 0; i < 8; i++) {
		VirtualMesh::Pose pose;
		for (int b = 0; b < BONES; b++) {
			const Vector3 axis = Vector3(random.randfn(0.0, 1.0), random.randfn(0.0, 1.0), random.randfn(0.0, 1.0)).normalized();
			pose.bones.push_back(Transform3D(Basis(axis, random.randf() * 2.0f), Vector3()));
		}
		REQUIRE(vm->measure_pose(pose));
		auto get_bend = [&](const int32_t *p_list) {
			const int32_t *pairs = skin.ptr() + p_list[0] + p_list[1];
			float bend = 0.0f;
			for (int k = 0; k < p_list[2]; k++) {
				bend = MAX(bend, pose.turn[pairs[k]] * VirtualGeometryBuilder::bits_to_float(pairs[p_list[2] + k]));
			}
			return bend;
		};
		for (int c = 0; c < vm->get_cluster_count(); c++) {
			const int32_t *lists = skin.ptr() + c * VirtualMesh::SKIN_STRIDE;
			const float bound = get_bend(lists);
			shrinking += get_bend(lists + 3) < bound && lists[4] > 0 && vm->get_cluster_lod()[c * VirtualMesh::LOD_STRIDE + 9] < FLT_MAX ? 1 : 0;
			const int32_t *range = ranges.ptr() + c * VirtualMesh::RANGE_STRIDE;
			if (range[2] == 0) {
				CHECK(bound == 0.0f); // The source has no error.
				continue;
			}
			float exact = 0.0f;
			for (int t = range[0]; t < range[0] + range[1]; t++) {
				const int a = indices[t];
				const int b = indices[t % 3 == 2 ? t - 2 : t + 1];
				const Vector3 edge = vertices[a] - vertices[b];
				Vector3 difference;
				for (int k = 0; k < 4; k++) {
					difference += pose.bones[bones[a * 4 + k]].basis.xform(edge) * weights[a * 4 + k];
					difference -= pose.bones[bones[b * 4 + k]].basis.xform(edge) * weights[b * 4 + k];
				}
				exact = MAX(exact, float(difference.length()) * 0.25f);
			}
			too_small += bound < exact * 0.999f ? 1 : 0;
			bound_sum += bound;
			exact_sum += exact;
		}
	}
	CHECK(too_small == 0);
	CHECK(shrinking == 0);
	CHECK(exact_sum > 0.0);
	CHECK(bound_sum < exact_sum * 2.5); // But not much larger than it has to be.
}

TEST_CASE("[VirtualGeometry] Skinned meshes keep their bones in a file") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	Array arrays = make_skinned_grid_arrays(32, 3);
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	const String path = TestUtils::get_temp_path("skinned.res");
	REQUIRE(ResourceSaver::save(vm, path) == OK);
	const Ref<VirtualMesh> loaded = ResourceLoader::load(path, "", ResourceFormatLoader::CACHE_MODE_IGNORE);
	REQUIRE(loaded.is_valid());
	CHECK(loaded->is_skinned());
	CHECK(loaded->get_cluster_skin() == vm->get_cluster_skin());
	CHECK(loaded->get_bone_pairs() == vm->get_bone_pairs());
	CHECK(loaded->get_arrays()[Mesh::ARRAY_WEIGHTS] == arrays[Mesh::ARRAY_WEIGHTS]);

	// The same weights with room for 8 bones per vertex.
	Array wide = arrays.duplicate();
	PackedInt32Array wide_bones;
	PackedFloat32Array wide_weights;
	const PackedInt32Array narrow_bones = arrays[Mesh::ARRAY_BONES];
	const PackedFloat32Array narrow_weights = arrays[Mesh::ARRAY_WEIGHTS];
	for (int i = 0; i < narrow_bones.size(); i += 4) {
		wide_bones.append_array(narrow_bones.slice(i, i + 4));
		wide_bones.append_array({ 0, 0, 0, 0 });
		wide_weights.append_array(narrow_weights.slice(i, i + 4));
		wide_weights.append_array({ 0.0f, 0.0f, 0.0f, 0.0f });
	}
	wide[Mesh::ARRAY_BONES] = wide_bones;
	wide[Mesh::ARRAY_WEIGHTS] = wide_weights;
	Ref<VirtualMesh> eight;
	eight.instantiate();
	REQUIRE(eight->create_from_arrays(wide) == OK);
	CHECK(eight->get_cluster_skin() == vm->get_cluster_skin());

	// Lists that point outside are not followed.
	PackedInt32Array skin = vm->get_cluster_skin();
	skin.set(0, skin.size());
	loaded->set_cluster_skin(skin);
	CHECK_FALSE(loaded->is_skinned());

	ERR_PRINT_OFF;
	PackedFloat32Array weights = arrays[Mesh::ARRAY_WEIGHTS];
	weights.resize(weights.size() - 1);
	arrays[Mesh::ARRAY_WEIGHTS] = weights;
	CHECK(vm->create_from_arrays(arrays) != OK);
	ERR_PRINT_ON;

	// Not skinned any more.
	REQUIRE(vm->create_from_arrays(make_grid_arrays(16)) == OK);
	CHECK_FALSE(vm->is_skinned());
	CHECK(vm->get_cluster_skin().is_empty());
}

// The grid with 8 bones along x, all of which move every vertex.
inline Array make_wide_skinned_grid_arrays(int p_cells) {
	constexpr int BONES = 8;
	Array arrays = make_grid_arrays(p_cells);
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	PackedInt32Array bones;
	PackedFloat32Array weights;
	for (const Vector3 &v : vertices) {
		float sum = 0.0f;
		float weight[BONES];
		for (int b = 0; b < BONES; b++) {
			const float distance = v.x / 10.0f * BONES - 0.5f - b;
			weight[b] = Math::exp(-distance * distance * 0.2f);
			sum += weight[b];
		}
		for (int b = 0; b < BONES; b++) {
			bones.push_back(b);
			weights.push_back(weight[b] / sum);
		}
	}
	arrays[Mesh::ARRAY_BONES] = bones;
	arrays[Mesh::ARRAY_WEIGHTS] = weights;
	return arrays;
}

// The corners of the cut for p_camera, moved by p_pose the way the vertex shader does it.
inline PackedVector3Array posed_corners(const VirtualMesh &p_mesh, const VirtualMesh::CameraState &p_camera, const VirtualMesh::Pose &p_pose) {
	const Array arrays = p_mesh.get_arrays();
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	const PackedByteArray skin = VirtualGeometryCuller::build_vertex_skin(arrays[Mesh::ARRAY_BONES], arrays[Mesh::ARRAY_WEIGHTS]);
	const int stride = skin.size() / vertices.size() / sizeof(uint16_t);
	PackedVector3Array corners;
	for (int index : posed_cut(p_mesh, p_camera, &p_pose)) {
		const uint16_t *values = reinterpret_cast<const uint16_t *>(skin.ptr()) + index * stride;
		Vector3 moved;
		for (int k = 0; k < stride; k += 8) {
			for (int j = k; j < k + 4; j++) {
				moved += p_pose.bones[values[j]].xform(vertices[index]) * (values[j + 4] / 65535.0f);
			}
		}
		corners.push_back(moved);
	}
	return corners;
}

TEST_CASE("[VirtualGeometry] Skinned meshes in a file of pages are the same in every pose") {
	for (const int influences : { 4, 8 }) {
		CAPTURE(influences);
		const int bone_count = influences == 8 ? 8 : 4;
		const Array arrays = influences == 8 ? make_wide_skinned_grid_arrays(96) : make_skinned_grid_arrays(96, bone_count);
		Ref<VirtualMesh> mesh;
		mesh.instantiate();
		REQUIRE(mesh->create_from_arrays(arrays) == OK);
		const String path = TestUtils::get_temp_path("skinned.vpages");
		REQUIRE(mesh->save_pages(path) == OK);
		const Ref<VirtualGeometryPages> in_memory = mesh->get_pages();

		Ref<VirtualGeometryPages> in_file;
		in_file.instantiate();
		REQUIRE(in_file->open(path) == OK);
		REQUIRE(in_file->page_count > in_file->root_page_count);
		CHECK(in_file->skin_stride == uint32_t(influences) * 4);
		CHECK(in_file->get_bone_count() == uint32_t(bone_count));
		CHECK(in_file->bone_bounds == VirtualGeometryPages::measure_bone_bounds(mesh->get_arrays(), bone_count));
		LocalVector<uint32_t> numbers;
		for (uint32_t i = 0; i < in_file->page_count; i++) {
			numbers.push_back(i);
		}
		const uint32_t page_size = in_file->get_page_size();
		LocalVector<uint8_t> bytes;
		bytes.resize(in_file->page_count * page_size);
		REQUIRE(in_file->read_pages(numbers, bytes.ptr()) == OK);
		bool same = true;
		for (uint32_t i = 0; i < in_file->page_count; i++) {
			same = same && memcmp(&bytes[i * page_size], in_memory->get_page(i), page_size) == 0;
		}
		CHECK(same);

		Ref<VirtualMeshPages> resource;
		resource.instantiate();
		resource->set_pages(in_file);
		Ref<VirtualMesh> paged;
		paged.instantiate();
		paged->set_pages_resource(resource);
		REQUIRE_FALSE(paged->is_in_memory());
		REQUIRE(paged->is_skinned());
		CHECK(paged->get_bone_count() == mesh->get_bone_count());
		CHECK(paged->get_cluster_skin() == mesh->get_cluster_skin());
		CHECK(paged->get_bone_pairs() == mesh->get_bone_pairs());

		// Every corner of every cluster has the bones and weights it had, as the renderer gets them.
		const Array paged_arrays = paged->get_arrays();
		const PackedByteArray skin = VirtualGeometryCuller::build_vertex_skin(arrays[Mesh::ARRAY_BONES], mesh->get_arrays()[Mesh::ARRAY_WEIGHTS]);
		const PackedByteArray paged_skin = VirtualGeometryCuller::build_vertex_skin(paged_arrays[Mesh::ARRAY_BONES], paged_arrays[Mesh::ARRAY_WEIGHTS]);
		const PackedInt32Array ranges = mesh->get_cluster_ranges();
		const PackedInt32Array paged_ranges = paged->get_cluster_ranges();
		const PackedInt32Array indices = mesh->get_cluster_indices();
		const PackedInt32Array paged_indices = paged->get_cluster_indices();
		REQUIRE(paged_ranges.size() == ranges.size());
		int different = 0;
		for (int c = 0; c < mesh->get_cluster_count(); c++) {
			for (int i = 0; i < ranges[c * 3 + 1]; i++) {
				const int from = indices[ranges[c * 3] + i] * influences * 4;
				const int paged_from = paged_indices[paged_ranges[c * 3] + i] * influences * 4;
				different += memcmp(skin.ptr() + from, paged_skin.ptr() + paged_from, influences * 4) != 0;
			}
		}
		CHECK(different == 0);

		HashSet<int> sizes;
		for (const float angle : { 0.0f, 0.2f, -0.35f, 0.6f, 1.1f }) {
			const VirtualMesh::Pose pose = make_grid_pose(*mesh.ptr(), bone_count, angle);
			const VirtualMesh::Pose paged_pose = make_grid_pose(*paged.ptr(), bone_count, angle);
			for (const float distance : { 3.0f, 30.0f, 300.0f }) {
				VirtualMesh::CameraState camera;
				camera.position = Vector3(5, distance, 5);
				camera.pixels_per_unit = 200.0f;
				const PackedVector3Array corners = posed_corners(*mesh.ptr(), camera, pose);
				CHECK(corners == posed_corners(*paged.ptr(), camera, paged_pose));
				sizes.insert(corners.size());
			}
		}
		CHECK(sizes.size() > 5); // The poses and distances really give different cuts.
	}
}

TEST_CASE("[VirtualGeometry] Broken and older files of skinned pages are refused") {
	Ref<VirtualMesh> mesh;
	mesh.instantiate();
	REQUIRE(mesh->create_from_arrays(make_skinned_grid_arrays(64, 3)) == OK);
	const String path = TestUtils::get_temp_path("skinned.vpages");
	REQUIRE(mesh->save_pages(path) == OK);
	const PackedByteArray good = FileAccess::get_file_as_bytes(path);
	const String broken_path = TestUtils::get_temp_path("broken.vpages");
	const auto open_changed = [&](int p_at, uint8_t p_value) {
		PackedByteArray bad = good;
		bad.write[p_at] = p_value;
		Ref<FileAccess> f = FileAccess::open(broken_path, FileAccess::WRITE);
		f->store_buffer(bad);
		f.unref();
		Ref<VirtualGeometryPages> pages;
		pages.instantiate();
		const Error err = pages->open(broken_path);
		CHECK((err == OK) == (pages->page_count > 0));
		if (err == OK) {
			LocalVector<uint32_t> all;
			for (uint32_t i = 0; i < pages->page_count; i++) {
				all.push_back(i);
			}
			LocalVector<uint8_t> bytes;
			bytes.resize(pages->page_count * pages->get_page_size());
			pages->read_pages(all, bytes.ptr());
		}
		return err;
	};
	ERR_PRINT_OFF;
	CHECK(open_changed(4, VirtualGeometryPages::FILE_VERSION) == OK); // Not changed.
	CHECK(open_changed(4, 2) == ERR_FILE_UNRECOGNIZED); // The version before bones.
	CHECK(open_changed(64, 0) == ERR_FILE_CORRUPT); // Bones without a size.
	CHECK(open_changed(64, 12) == ERR_FILE_CORRUPT);
	CHECK(open_changed(64, 32) == ERR_FILE_CORRUPT);
	CHECK(open_changed(76, 2) == ERR_FILE_CORRUPT); // Fewer bones than the clusters have.
	RandomPCG random(7);
	for (int i = 0; i < 300; i++) {
		open_changed(random.rand() % (i < 100 ? 80 : good.size()), random.rand()); // Must not crash.
	}

	// Vertices that refer to a bone no pose has.
	Array arrays = mesh->get_arrays().duplicate();
	PackedInt32Array bones = arrays[Mesh::ARRAY_BONES];
	bones.fill(99);
	arrays[Mesh::ARRAY_BONES] = bones;
	mesh->set_arrays(arrays);
	REQUIRE(mesh->is_skinned());
	REQUIRE(mesh->get_pages().is_valid());
	REQUIRE(mesh->get_pages()->save(broken_path) == OK);
	Ref<VirtualGeometryPages> pages;
	pages.instantiate();
	CHECK(pages->open(broken_path) == ERR_FILE_CORRUPT);
	ERR_PRINT_ON;
}

TEST_CASE("[SceneTree][VirtualGeometry] A skinned mesh from pages is drawn like one in memory") {
	Ref<VirtualMesh> meshes[2]; // In memory and in a file.
	meshes[0].instantiate();
	REQUIRE(meshes[0]->create_from_arrays(make_skinned_grid_arrays(96, 2)) == OK);
	const String path = TestUtils::get_temp_path("skinned.vpages");
	REQUIRE(meshes[0]->save_pages(path) == OK);
	const String mesh_path = TestUtils::get_temp_path("skinned_paged.res");
	REQUIRE(ResourceSaver::save(meshes[0], mesh_path) == OK);
	meshes[1] = ResourceLoader::load(mesh_path, "", ResourceFormatLoader::CACHE_MODE_IGNORE);
	REQUIRE(meshes[1].is_valid());
	REQUIRE_FALSE(meshes[1]->is_in_memory());

	Skeleton3D *skeleton = memnew(Skeleton3D);
	skeleton->add_bone("near");
	skeleton->add_bone("far");
	skeleton->set_bone_parent(1, 0);
	skeleton->set_bone_rest(1, Transform3D(Basis(), Vector3(5, 0, 0)));
	skeleton->reset_bone_poses();
	Camera3D *camera = memnew(Camera3D);
	Window *root = SceneTree::get_singleton()->get_root();
	root->add_child(skeleton);
	root->add_child(camera);
	camera->set_global_position(Vector3(5, 60, 5));
	VirtualMeshInstance3D *instances[2];
	VirtualMultiMeshInstance3D *copies[2];
	TypedArray<Transform3D> transforms;
	transforms.resize(1);
	ERR_PRINT_OFF; // It says that it can't show poses here.
	for (int i = 0; i < 2; i++) {
		instances[i] = memnew(VirtualMeshInstance3D);
		instances[i]->set_virtual_mesh(meshes[i]);
		instances[i]->set_skeleton_path(NodePath(".."));
		skeleton->add_child(instances[i]);
		copies[i] = memnew(VirtualMultiMeshInstance3D);
		copies[i]->set_instance_transforms(transforms);
		copies[i]->set_virtual_mesh(meshes[i]);
		root->add_child(copies[i]);
	}
	ERR_PRINT_ON;
	ErrorDetector errors;
	HashSet<int> counts;
	for (const float angle : { 0.0f, 0.4f, 0.9f, 1.5f }) {
		skeleton->set_bone_pose_rotation(1, Quaternion(Vector3(0, 0, 1), angle));
		skeleton->set_bone_pose_scale(1, Vector3(1.0f + angle * 7.0f, 1, 1));
		skeleton->force_update_all_bone_transforms();
		skeleton->notification(Skeleton3D::NOTIFICATION_UPDATE_SKELETON);
		for (int i = 0; i < 2; i++) {
			instances[i]->update_cut_for_camera(camera);
			copies[i]->set_instance_pose_from_skeleton(0, skeleton);
		}
		CHECK(instances[1]->get_drawn_triangle_count() == instances[0]->get_drawn_triangle_count());
		counts.insert(instances[1]->get_drawn_triangle_count());
	}
	CHECK_FALSE(errors.has_error);
	CHECK(counts.size() > 1); // The cut follows the pose.
	CHECK(copies[1]->get_page_count() > 0);
	for (int i = 0; i < 2; i++) {
		memdelete(copies[i]);
	}
	memdelete(skeleton);
	memdelete(camera);
}

TEST_CASE("[SceneTree][VirtualGeometry] Meshes with custom vertex data are drawn without it") {
	Array arrays = make_skinned_grid_arrays(16, 2);
	PackedFloat32Array custom; // What a glTF file with three UV sets has.
	custom.resize_initialized(PackedVector3Array(arrays[Mesh::ARRAY_VERTEX]).size() * 2);
	arrays[Mesh::ARRAY_CUSTOM0] = custom;
	Ref<VirtualMesh> vm;
	vm.instantiate();
	ERR_PRINT_OFF;
	const Error err = vm->create_from_arrays(arrays);
	ERR_PRINT_ON;
	REQUIRE(err == OK);
	CHECK(vm->get_arrays()[Mesh::ARRAY_CUSTOM0].get_type() == Variant::NIL);

	VirtualMeshInstance3D *instance = memnew(VirtualMeshInstance3D);
	instance->set_virtual_mesh(vm);
	SceneTree::get_singleton()->get_root()->add_child(instance);
	CHECK(RS::get_singleton()->mesh_get_surface_count(instance->get_base()) == 1);
	memdelete(instance);
}

TEST_CASE("[VirtualGeometry] Bone weights add up to one") {
	Array arrays = make_skinned_grid_arrays(16, 2);
	const PackedFloat32Array exact = arrays[Mesh::ARRAY_WEIGHTS];
	PackedFloat32Array weights = exact;
	for (int i = 4; i < weights.size(); i++) {
		weights.set(i, weights[i] * 0.8f);
	}
	for (int i = 0; i < 4; i++) {
		weights.set(i, 0.0f); // The first vertex has none.
	}
	arrays[Mesh::ARRAY_WEIGHTS] = weights;
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(arrays) == OK);
	const PackedFloat32Array stored = vm->get_arrays()[Mesh::ARRAY_WEIGHTS];
	REQUIRE(stored.size() == exact.size());
	CHECK(stored[0] == 1.0f);
	bool same = true;
	for (int i = 4; i < stored.size(); i++) {
		same = same && Math::is_equal_approx(stored[i], exact[i]);
	}
	CHECK(same);
}

TEST_CASE("[SceneTree][VirtualGeometry] VirtualMeshInstance3D follows a skeleton") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(make_skinned_grid_arrays(64, 2)) == OK);

	Skeleton3D *skeleton = memnew(Skeleton3D);
	skeleton->add_bone("near");
	skeleton->add_bone("far");
	skeleton->set_bone_parent(1, 0);
	skeleton->set_bone_rest(1, Transform3D(Basis(), Vector3(5, 0, 0)));
	skeleton->reset_bone_poses();
	VirtualMeshInstance3D *instance = memnew(VirtualMeshInstance3D);
	instance->set_virtual_mesh(vm);
	instance->set_skeleton_path(NodePath(".."));
	skeleton->add_child(instance);
	Camera3D *camera = memnew(Camera3D);
	Window *root = SceneTree::get_singleton()->get_root();
	root->add_child(skeleton);
	root->add_child(camera);
	REQUIRE(instance->get_skin_reference().is_valid());
	CHECK(instance->get_skin().is_null());

	camera->set_global_position(Vector3(5, 60, 5));
	instance->update_cut_for_camera(camera);
	const int rest = instance->get_drawn_triangle_count();

	// The far half swings up, next to the camera.
	skeleton->set_bone_pose_rotation(1, Quaternion(Vector3(0, 0, 1), Math::PI * 0.5f));
	skeleton->set_bone_pose_scale(1, Vector3(11, 1, 1));
	skeleton->force_update_all_bone_transforms();
	skeleton->notification(Skeleton3D::NOTIFICATION_UPDATE_SKELETON);
	instance->update_cut_for_camera(camera);
	CHECK(instance->get_drawn_triangle_count() > rest);

	// Without a skeleton it is back in its bind pose.
	instance->set_skeleton_path(NodePath());
	CHECK(instance->get_skin_reference().is_null());
	instance->update_cut_for_camera(camera);
	CHECK(instance->get_drawn_triangle_count() <= rest);

	// The skeleton can go first.
	instance->set_skeleton_path(NodePath(".."));
	instance->reparent(root);
	memdelete(skeleton);
	instance->update_cut_for_camera(camera);
	CHECK(instance->get_drawn_triangle_count() <= rest);

	memdelete(camera);
	memdelete(instance);
}

TEST_CASE("[VirtualGeometry] Chunk bounds never hide a cluster of the cut") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(make_grid_arrays(128)) == OK);
	const PackedFloat32Array lod = vm->get_cluster_lod();
	const PackedFloat32Array chunks = VirtualGeometryCuller::build_chunks(lod);
	const int cluster_count = vm->get_cluster_count();
	const int chunk_count = chunks.size() / VirtualGeometryCuller::CHUNK_STRIDE;
	REQUIRE(chunk_count == (cluster_count + 63) / 64);
	REQUIRE(chunk_count > 1);

	// Same as error_at() in the shader.
	const auto error_at = [](const Vector3 &p_eye, const float *p_sphere) {
		if (p_sphere[4] >= FLT_MAX) {
			return FLT_MAX;
		}
		const float distance = Vector3(p_sphere[0], p_sphere[1], p_sphere[2]).distance_to(p_eye) - p_sphere[3];
		return p_sphere[4] / MAX(distance, 1e-6f);
	};
	int skippable = 0;
	int broken = 0;
	for (const float distance : { 1.0f, 30.0f, 1000.0f }) {
		const Vector3 eye(distance, distance, 5.0f);
		for (int chunk = 0; chunk < chunk_count; chunk++) {
			const float bound = error_at(eye, chunks.ptr() + chunk * VirtualGeometryCuller::CHUNK_STRIDE);
			skippable += bound < 1e-3f ? 1 : 0;
			for (int c = chunk * 64; c < MIN((chunk + 1) * 64, cluster_count); c++) {
				broken += error_at(eye, lod.ptr() + c * VirtualMesh::LOD_STRIDE + 5) > bound ? 1 : 0;
			}
		}
	}
	CHECK(broken == 0);
	CHECK(skippable > 0);
}

TEST_CASE("[VirtualGeometry] Chunks of a skinned mesh list every bone of their clusters") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(make_skinned_grid_arrays(128, 6)) == OK);
	const PackedInt32Array skin = vm->get_cluster_skin();
	const VirtualGeometryCuller::SkinTables tables = VirtualGeometryCuller::build_skin_tables(skin, vm->get_cluster_count());
	const int cluster_count = vm->get_cluster_count();
	const int chunk_count = (cluster_count + 63) / 64;
	REQUIRE(chunk_count > 1);
	REQUIRE(tables.first_chunk == uint32_t(skin.size()));
	CHECK(memcmp(tables.clusters.ptr(), skin.ptr(), skin.size() * sizeof(int32_t)) == 0);
	int missing = 0;
	int partial = 0;
	for (int c = 0; c < cluster_count; c++) {
		const int32_t *chunk = tables.clusters.ptr() + tables.first_chunk + c / 64 * 3;
		const int32_t *parent = skin.ptr() + c * VirtualMesh::SKIN_STRIDE + 3;
		REQUIRE(chunk[0] + chunk[1] + chunk[2] * 2 <= tables.clusters.size());
		partial += chunk[1] < 6 ? 1 : 0;
		for (int k = 0; k < parent[1] + parent[2]; k++) {
			const bool is_bone = k < parent[1];
			const int32_t *list = tables.clusters.ptr() + chunk[0] + (is_bone ? 0 : chunk[1]);
			bool found = false;
			for (int i = 0; i < chunk[is_bone ? 1 : 2]; i++) {
				// Pairs also need the largest bend.
				found = found || (list[i] == skin[parent[0] + k] && (is_bone || VirtualGeometryBuilder::bits_to_float(list[chunk[2] + i]) >= VirtualGeometryBuilder::bits_to_float(skin[parent[0] + parent[2] + k])));
			}
			missing += found ? 0 : 1;
		}
	}
	CHECK(missing == 0);
	CHECK(partial > 0);

	// Clusters without an error get one from a pose, seen from where they are.
	const PackedFloat32Array lod = vm->get_cluster_lod();
	const VirtualGeometryCuller::Tables clusters = VirtualGeometryCuller::build_tables(lod, vm->get_cluster_ranges(), vm->get_cluster_cull(), nullptr, true);
	const VirtualGeometryCuller::Group *groups = reinterpret_cast<const VirtualGeometryCuller::Group *>(clusters.groups.ptr());
	int wrong = 0;
	for (int c = 0; c < cluster_count; c++) {
		wrong += memcmp(groups[clusters.clusters[c * 4]].sphere, lod.ptr() + c * VirtualMesh::LOD_STRIDE, 4 * sizeof(float)) != 0 ? 1 : 0;
	}
	CHECK(wrong == 0);

	const PackedByteArray vertices = VirtualGeometryCuller::build_vertex_skin({ 1, 2, 3, 65535 }, { 0.5f, 0.25f, 0.0f, 1.0f });
	REQUIRE(vertices.size() == 16);
	const uint16_t expected[8] = { 1, 2, 3, 65535, 32767, 16383, 0, 65535 };
	CHECK(memcmp(vertices.ptr(), expected, sizeof(expected)) == 0);
}

TEST_CASE("[VirtualGeometry] The tables for the GPU say the same of every cluster") {
	const PagedGrid grid(128);
	const PackedFloat32Array lod = grid.mesh->get_cluster_lod();
	const PackedFloat32Array cull = grid.mesh->get_cluster_cull();
	const int cluster_count = grid.mesh->get_cluster_count();
	for (const VirtualGeometryPages *pages : { (const VirtualGeometryPages *)nullptr, &grid.pages }) {
		const PackedInt32Array ranges = pages != nullptr ? pages->cluster_ranges : grid.mesh->get_cluster_ranges();
		const VirtualGeometryCuller::Tables tables = VirtualGeometryCuller::build_tables(lod, ranges, cull, pages);
		const VirtualGeometryCuller::Group *groups = reinterpret_cast<const VirtualGeometryCuller::Group *>(tables.groups.ptr());
		const int group_count = tables.groups.size() / sizeof(VirtualGeometryCuller::Group);
		CHECK(group_count < cluster_count / 2);
		REQUIRE(tables.clusters.size() == cluster_count * 4);
		REQUIRE(tables.spheres.size() == cluster_count * 4);
		int wrong = 0;
		for (int c = 0; c < cluster_count; c++) {
			const int32_t *cluster = tables.clusters.ptr() + c * 4;
			for (int i = 0; i < 2; i++) {
				REQUIRE(cluster[i] < group_count);
				const VirtualGeometryCuller::Group &group = groups[cluster[i]];
				const float *from = lod.ptr() + c * VirtualMesh::LOD_STRIDE + i * 5;
				wrong += group.error != from[4] ? 1 : 0;
				if (from[4] > 0.0f && from[4] < FLT_MAX) {
					wrong += memcmp(group.sphere, from, sizeof(group.sphere)) != 0 ? 1 : 0;
				}
				if (pages != nullptr) {
					wrong += group.page != (i == 0 ? pages->cluster_pages[c].child_page : pages->cluster_pages[c].page) ? 1 : 0;
				}
			}
			wrong += memcmp(cluster + 2, ranges.ptr() + c * VirtualMesh::RANGE_STRIDE, 2 * sizeof(int32_t)) != 0 ? 1 : 0;
			wrong += memcmp(tables.spheres.ptr() + c * 4, cull.ptr() + c * VirtualMesh::CULL_STRIDE, 4 * sizeof(float)) != 0 ? 1 : 0;
		}
		CHECK(wrong == 0);
	}
}

// Splits the grid's triangles in two along a wavy line, each half with its own vertices.
inline void split_grid(int p_cells, Array r_halves[2]) {
	const Array grid = make_grid_arrays(p_cells);
	const PackedVector3Array vertices = grid[Mesh::ARRAY_VERTEX];
	const PackedInt32Array indices = grid[Mesh::ARRAY_INDEX];
	for (int half = 0; half < 2; half++) {
		PackedVector3Array v;
		PackedInt32Array idx;
		HashMap<int, int> map;
		for (int i = 0; i < indices.size(); i += 6) { // Whole cells.
			const int cell = i / 6;
			const int x = cell % p_cells;
			const int z = cell / p_cells;
			const bool second = x > p_cells / 2 + int(p_cells * 0.2f * Math::sin(z * 0.3f));
			if (second != (half == 1)) {
				continue;
			}
			for (int k = 0; k < 6; k++) {
				const int g = indices[i + k];
				if (!map.has(g)) {
					map[g] = v.size();
					v.push_back(vertices[g]);
				}
				idx.push_back(map[g]);
			}
		}
		r_halves[half].resize(Mesh::ARRAY_MAX);
		r_halves[half][Mesh::ARRAY_VERTEX] = v;
		r_halves[half][Mesh::ARRAY_INDEX] = idx;
	}
}

// Cracks between two halves drawn at the cuts for two different distances.
inline int seam_cracks(const Ref<VirtualMesh> &p_a, const Ref<VirtualMesh> &p_b, float p_error_a, float p_error_b) {
	PackedVector3Array vertices = p_a->get_arrays()[Mesh::ARRAY_VERTEX];
	const int offset = vertices.size();
	vertices.append_array(p_b->get_arrays()[Mesh::ARRAY_VERTEX]);
	PackedInt32Array indices = p_a->get_cut_indices(Vector3(5, 20, 5), 500.0f, p_error_a);
	for (const int32_t i : p_b->get_cut_indices(Vector3(5, 20, 5), 500.0f, p_error_b)) {
		indices.push_back(i + offset);
	}
	return crack_edges(vertices, indices, 10.0f);
}

TEST_CASE("[VirtualGeometry] Surfaces of one mesh stay connected at any two cuts") {
	Array halves[2];
	split_grid(64, halves);
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, halves[0]);
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, halves[1]);
	Ref<VirtualMesh> locked[2];
	Ref<VirtualMesh> loose[2];
	for (int i = 0; i < 2; i++) {
		locked[i].instantiate();
		REQUIRE(locked[i]->create_from_mesh(mesh, i) == OK); // Finds the seam itself.
		loose[i].instantiate();
		REQUIRE(loose[i]->create_from_arrays(halves[i]) == OK);
		CHECK(locked[i]->get_root_triangle_count() < locked[i]->get_source_triangle_count() / 2);
	}
	CHECK(seam_cracks(locked[0], locked[1], 0.0f, 0.0f) == 0);
	CHECK(seam_cracks(locked[0], locked[1], 1e6f, 0.0f) == 0);
	CHECK(seam_cracks(locked[0], locked[1], 1e6f, 1e6f) == 0);
	// Without the seam positions there are cracks, so the checks above mean something.
	CHECK(seam_cracks(loose[0], loose[1], 1e6f, 0.0f) > 0);
}

#ifdef TOOLS_ENABLED
TEST_CASE("[SceneTree][VirtualGeometry] The import option replaces detailed meshes") {
	Array halves[2];
	split_grid(64, halves);
	Ref<ArrayMesh> detailed;
	detailed.instantiate();
	Ref<StandardMaterial3D> materials[2];
	for (int i = 0; i < 2; i++) {
		materials[i].instantiate();
		detailed->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, halves[i]);
		detailed->surface_set_material(i, materials[i]);
	}
	Ref<ArrayMesh> simple;
	simple.instantiate();
	simple->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, make_grid_arrays(4));

	Node3D *scene = memnew(Node3D);
	const auto add = [&](const String &p_name, const Ref<ArrayMesh> &p_mesh) {
		MeshInstance3D *instance = memnew(MeshInstance3D);
		instance->set_name(p_name);
		instance->set_mesh(p_mesh);
		scene->add_child(instance);
		instance->set_owner(scene);
		return instance;
	};
	MeshInstance3D *rock = add("Rock", detailed);
	rock->set_position(Vector3(1, 2, 3));
	rock->set_cast_shadows_setting(GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
	Node3D *child = memnew(Node3D);
	child->set_name("Child");
	rock->add_child(child);
	child->set_owner(scene);
	rock->hide();
	add("Twin", detailed);
	add("Animated", detailed);
	Ref<Animation> animation;
	animation.instantiate();
	animation->track_set_path(animation->add_track(Animation::TYPE_VALUE), NodePath("Animated:mesh:surface_0/material:albedo_color"));
	animation->track_set_path(animation->add_track(Animation::TYPE_VALUE), NodePath("Twin:visible"));
	Ref<AnimationLibrary> library;
	library.instantiate();
	library->add_animation("glow", animation);
	AnimationPlayer *player = memnew(AnimationPlayer);
	scene->add_child(player);
	player->set_owner(scene);
	player->add_animation_library("", library);
	add("Simple", simple);

	Ref<VirtualGeometryImportPlugin> plugin;
	plugin.instantiate();
	HashMap<StringName, Variant> options;
	options["meshes/virtual_geometry"] = false;
	options["meshes/virtual_geometry_min_triangles"] = 1000;
	plugin->pre_process(scene, options);
	plugin->post_process(scene, options);
	CHECK(Object::cast_to<MeshInstance3D>(scene->get_node(NodePath("Rock"))) != nullptr);

	// On, but imported as something that needs the meshes.
	options["meshes/virtual_geometry"] = true;
	plugin->set_scene_import_type("MeshLibrary");
	plugin->pre_process(scene, options);
	plugin->post_process(scene, options);
	CHECK(Object::cast_to<MeshInstance3D>(scene->get_node(NodePath("Rock"))) != nullptr);

	plugin->set_scene_import_type("PackedScene");
	plugin->pre_process(scene, options);
	plugin->post_process(scene, options);
	const VirtualMultiMeshInstance3D *first = Object::cast_to<VirtualMultiMeshInstance3D>(scene->get_node(NodePath("Rock")));
	const VirtualMultiMeshInstance3D *second = Object::cast_to<VirtualMultiMeshInstance3D>(scene->get_node(NodePath("Rock/Rock_surface_1")));
	const VirtualMultiMeshInstance3D *twin = Object::cast_to<VirtualMultiMeshInstance3D>(scene->get_node(NodePath("Twin")));
	REQUIRE(first != nullptr);
	REQUIRE(second != nullptr);
	REQUIRE(twin != nullptr);
	CHECK(first->get_position() == Vector3(1, 2, 3));
	CHECK(second->get_position() == Vector3());
	CHECK_FALSE(first->is_visible());
	CHECK(second->is_visible()); // Hidden by its parent only.
	CHECK(second->get_owner() == scene);
	CHECK(second->get_cast_shadows_setting() == GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
	CHECK(first->get_virtual_mesh()->get_material() == materials[0]);
	CHECK(second->get_virtual_mesh()->get_material() == materials[1]);
	CHECK(first->get_virtual_mesh()->get_source_triangle_count() + second->get_virtual_mesh()->get_source_triangle_count() == 64 * 64 * 2);
	CHECK(twin->get_virtual_mesh() == first->get_virtual_mesh()); // Built once.
	CHECK(scene->has_node(NodePath("Rock/Child")));
	CHECK(Object::cast_to<MeshInstance3D>(scene->get_node(NodePath("Simple"))) != nullptr);
	CHECK(Object::cast_to<MeshInstance3D>(scene->get_node(NodePath("Animated"))) != nullptr);
	memdelete(scene);
}

TEST_CASE("[SceneTree][VirtualGeometry] The import option for leaves grows them") {
	const Array arrays = make_leaves_arrays(600, 4, false);
	int vertex_counts[2] = {};
	for (int i = 0; i < 2; i++) {
		Ref<ArrayMesh> mesh;
		mesh.instantiate();
		mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays);
		Node3D *scene = memnew(Node3D);
		MeshInstance3D *instance = memnew(MeshInstance3D);
		instance->set_name("Tree");
		instance->set_mesh(mesh);
		scene->add_child(instance);
		instance->set_owner(scene);
		Ref<VirtualGeometryImportPlugin> plugin;
		plugin.instantiate();
		plugin->set_scene_import_type("PackedScene");
		HashMap<StringName, Variant> options;
		options["meshes/virtual_geometry"] = true;
		options["meshes/virtual_geometry_preserve_area"] = i == 1;
		plugin->pre_process(scene, options);
		plugin->post_process(scene, options);
		const VirtualMultiMeshInstance3D *tree = Object::cast_to<VirtualMultiMeshInstance3D>(scene->get_node(NodePath("Tree")));
		REQUIRE(tree != nullptr);
		vertex_counts[i] = tree->get_virtual_mesh()->get_vertex_count();
		memdelete(scene);
	}
	CHECK(vertex_counts[1] > vertex_counts[0]);
}

TEST_CASE("[SceneTree][VirtualGeometry] The import option for skinned meshes keeps their skeleton") {
	Array halves[2];
	split_grid(64, halves);
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	for (Array &half : halves) {
		PackedInt32Array bones;
		PackedFloat32Array weights;
		for (int i = 0; i < PackedVector3Array(half[Mesh::ARRAY_VERTEX]).size(); i++) {
			bones.append_array({ 0, 1, 0, 0 });
			weights.append_array({ 0.5f, 0.5f, 0.0f, 0.0f });
		}
		half[Mesh::ARRAY_BONES] = bones;
		half[Mesh::ARRAY_WEIGHTS] = weights;
		mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, half);
	}
	Ref<Skin> skin;
	skin.instantiate();
	skin->add_bind(0, Transform3D());
	skin->add_bind(1, Transform3D());
	Node3D *scene = memnew(Node3D);
	Skeleton3D *skeleton = memnew(Skeleton3D);
	skeleton->set_name("Skeleton");
	skeleton->add_bone("near");
	skeleton->add_bone("far");
	scene->add_child(skeleton);
	skeleton->set_owner(scene);
	for (const char *name : { "Body", "Rock" }) { // The second one has no bones.
		MeshInstance3D *instance = memnew(MeshInstance3D);
		instance->set_name(name);
		if (String(name) == "Body") {
			instance->set_mesh(mesh);
			instance->set_skin(skin);
			instance->set_skeleton_path(NodePath(".."));
		} else {
			Ref<ArrayMesh> rock;
			rock.instantiate();
			rock->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, make_grid_arrays(64));
			instance->set_mesh(rock);
		}
		skeleton->add_child(instance);
		instance->set_owner(scene);
	}

	Ref<VirtualGeometryImportPlugin> plugin;
	plugin.instantiate();
	plugin->set_scene_import_type("PackedScene");
	List<ResourceImporter::ImportOption> import_options;
	plugin->get_import_options("", &import_options);
	bool off = false;
	for (const ResourceImporter::ImportOption &option : import_options) {
		off = off || (option.option.name == "meshes/virtual_geometry_skinned" && option.default_value == Variant(false));
	}
	CHECK(off);
	HashMap<StringName, Variant> options;
	options["meshes/virtual_geometry"] = true;
	plugin->pre_process(scene, options);
	plugin->post_process(scene, options);
	CHECK(Object::cast_to<MeshInstance3D>(scene->get_node(NodePath("Skeleton/Body"))) != nullptr);

	options["meshes/virtual_geometry_skinned"] = true;
	plugin->pre_process(scene, options);
	plugin->post_process(scene, options);
	CHECK(Object::cast_to<MeshInstance3D>(scene->get_node(NodePath("Skeleton/Rock"))) != nullptr);
	int triangles = 0;
	for (const char *path : { "Skeleton/Body", "Skeleton/Body/Body_surface_1" }) {
		const VirtualMeshInstance3D *body = Object::cast_to<VirtualMeshInstance3D>(scene->get_node(NodePath(path)));
		REQUIRE(body != nullptr);
		CHECK(body->get_skin() == skin);
		CHECK(body->get_node_or_null(body->get_skeleton_path()) == skeleton);
		CHECK(body->get_owner() == scene);
		CHECK(body->get_virtual_mesh()->is_skinned());
		triangles += body->get_virtual_mesh()->get_source_triangle_count();
	}
	CHECK(triangles == 64 * 64 * 2);
	memdelete(scene);
}

TEST_CASE("[SceneTree][VirtualGeometry] The import option builds from uncompressed positions") {
	Array halves[2];
	split_grid(64, halves);
	Ref<ImporterMesh> importer_mesh;
	importer_mesh.instantiate();
	for (int i = 0; i < 2; i++) {
		importer_mesh->add_surface(Mesh::PRIMITIVE_TRIANGLES, halves[i], TypedArray<Array>(), Dictionary(), Ref<Material>(), "", Mesh::ARRAY_FLAG_COMPRESS_ATTRIBUTES);
	}
	Node3D *scene = memnew(Node3D);
	ImporterMeshInstance3D *importer_instance = memnew(ImporterMeshInstance3D);
	importer_instance->set_mesh(importer_mesh);
	scene->add_child(importer_instance);

	Ref<VirtualGeometryImportPlugin> plugin;
	plugin.instantiate();
	HashMap<StringName, Variant> options;
	options["meshes/virtual_geometry"] = true;
	plugin->pre_process(scene, options);

	// What the scene importer does in between.
	MeshInstance3D *instance = memnew(MeshInstance3D);
	instance->set_name("Rock");
	instance->set_mesh(importer_mesh->get_mesh());
	scene->remove_child(importer_instance);
	memdelete(importer_instance);
	scene->add_child(instance);
	instance->set_owner(scene);
	plugin->post_process(scene, options);

	const VirtualMultiMeshInstance3D *node = Object::cast_to<VirtualMultiMeshInstance3D>(scene->get_node(NodePath("Rock")));
	REQUIRE(node != nullptr);
	CHECK(PackedVector3Array(node->get_virtual_mesh()->get_arrays()[Mesh::ARRAY_VERTEX]) == PackedVector3Array(halves[0][Mesh::ARRAY_VERTEX]));
	memdelete(scene);
}
#endif

TEST_CASE("[VirtualGeometry] Culling spheres cover skewed copies") {
	const Basis turned(Vector3(0, 0, 1), Math::PI / 4);
	CHECK(VirtualGeometryCuller::get_largest_stretch(turned) == doctest::Approx(1.0f));
	CHECK(VirtualGeometryCuller::get_largest_stretch(turned * Basis::from_scale(Vector3(1, 3, 2))) == doctest::Approx(3.0f));
	// A turned copy in a node scaled along one axis: the longest column is only 7.1.
	const Basis skewed = Basis::from_scale(Vector3(1, 10, 1)) * turned;
	CHECK(VirtualGeometryCuller::get_largest_stretch(skewed) >= 10.0f);
	CHECK(VirtualGeometryCuller::get_largest_stretch(skewed) < 14.0f);
}

TEST_CASE("[SceneTree][VirtualGeometry] VirtualMultiMeshInstance3D draws many instances") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(make_grid_arrays(32)) == OK);

	VirtualMultiMeshInstance3D *field = memnew(VirtualMultiMeshInstance3D);
	SceneTree::get_singleton()->get_root()->add_child(field);
	TypedArray<Transform3D> transforms;
	for (int i = 0; i < 5; i++) {
		transforms.push_back(Transform3D(Basis(), Vector3(20.0f * i, 0, 0)));
	}
	field->set_instance_transforms(transforms);
	field->set_virtual_mesh(vm);

	// Tests run without a RenderingDevice: every instance draws the root cut.
	CHECK_FALSE(field->is_gpu_driven());
	CHECK(field->get_drawn_triangle_count() == 5 * vm->get_root_triangle_count());
	CHECK(field->get_cut_triangle_count() == field->get_drawn_triangle_count());
	CHECK(field->is_frustum_culling_enabled());
	CHECK(field->is_occlusion_culling_enabled());
	const AABB aabb = field->get_aabb();
	CHECK(aabb.has_point(Vector3(1, 0, 1)));
	CHECK(aabb.has_point(Vector3(89, 0, 9)));
	CHECK(field->get_instance_transforms().size() == 5);

	transforms.resize(2);
	field->set_instance_transforms(transforms);
	CHECK(field->get_drawn_triangle_count() == 2 * vm->get_root_triangle_count());
	CHECK_FALSE(field->get_aabb().has_point(Vector3(89, 0, 9)));

	memdelete(field);
}

TEST_CASE("[SceneTree][VirtualGeometry] VirtualMultiMeshInstance3D takes a pose for each instance") {
	Ref<VirtualMesh> vm;
	vm.instantiate();
	REQUIRE(vm->create_from_arrays(make_skinned_grid_arrays(16, 2)) == OK);
	VirtualMultiMeshInstance3D *field = memnew(VirtualMultiMeshInstance3D);
	SceneTree::get_singleton()->get_root()->add_child(field);
	TypedArray<Transform3D> transforms;
	transforms.resize(3);
	field->set_instance_transforms(transforms);
	PackedFloat32Array bones = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 1, 0, 7, 0, 0, 1, 0 };
	ERR_PRINT_OFF;
	field->set_instance_pose(0, bones); // There is no mesh yet.
	ERR_PRINT_ON;

	ErrorDetector errors;
	ERR_PRINT_OFF; // It says that it can't show poses here.
	field->set_virtual_mesh(vm);
	ERR_PRINT_ON;
	errors.clear();
	field->set_instance_pose(2, bones);
	Skeleton3D *skeleton = memnew(Skeleton3D);
	skeleton->add_bone("near");
	skeleton->add_bone("far");
	field->set_instance_pose_from_skeleton(1, skeleton);
	CHECK_FALSE(errors.has_error);

	ERR_PRINT_OFF;
	field->set_instance_pose(3, bones);
	CHECK(errors.has_error);
	errors.clear();
	field->set_instance_pose(0, bones.slice(0, 12));
	CHECK(errors.has_error);
	errors.clear();
	bones.set(3, NAN);
	field->set_instance_pose(0, bones);
	CHECK(errors.has_error);
	errors.clear();
	field->set_instance_pose_from_skeleton(1, nullptr);
	CHECK(errors.has_error);
	ERR_PRINT_ON;

	// In the bind pose without a renderer that knows poses.
	CHECK(field->get_aabb().is_equal_approx(vm->get_aabb()));

	// The poses go with the mesh.
	field->set_virtual_mesh(Ref<VirtualMesh>());
	ERR_PRINT_OFF;
	errors.clear();
	field->set_instance_pose(0, bones);
	CHECK(errors.has_error);
	errors.clear();
	field->set_instance_pose_from_skeleton(1, skeleton);
	CHECK(errors.has_error);
	ERR_PRINT_ON;
	memdelete(skeleton);
	memdelete(field);
}

} // namespace TestVirtualGeometry
