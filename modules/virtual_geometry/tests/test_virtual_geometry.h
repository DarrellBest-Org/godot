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

#include "../virtual_geometry_builder.h"
#include "../virtual_geometry_culler.h"
#include "../virtual_mesh.h"
#include "../virtual_mesh_instance_3d.h"
#include "../virtual_multi_mesh_instance_3d.h"

#include "core/templates/hash_map.h"
#include "core/templates/pair.h"
#include "scene/3d/camera_3d.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"
#include "scene/resources/mesh.h"
#include "tests/test_macros.h"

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

} // namespace TestVirtualGeometry
