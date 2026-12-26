/**************************************************************************/
/*  virtual_mesh.h                                                        */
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

#include "virtual_mesh_pages.h"

#include "core/io/resource.h"
#include "core/math/aabb.h"
#include "core/os/mutex.h"
#include "core/templates/local_vector.h"

class Material;
class Mesh;

// A mesh stored as a hierarchy of triangle clusters (VirtualGeometryBuilder)
// for continuous, crack-free LOD at any triangle count. Drawn by
// VirtualMeshInstance3D, which picks a cut of the hierarchy each frame so
// triangles stay about one pixel in size.
class VirtualMesh : public Resource {
	GDCLASS(VirtualMesh, Resource);
	RES_BASE_EXTENSION("vmesh");

public:
	// Per cluster: self sphere (center, radius, error), parent sphere (same).
	static constexpr int LOD_STRIDE = 10;
	// Per cluster: index offset, index count, level.
	static constexpr int RANGE_STRIDE = 3;
	// Per cluster: tight sphere (center, radius), normal cone (axis, cutoff).
	static constexpr int CULL_STRIDE = 8;
	// Per cluster, for its own and its parent's LOD sphere: where its bones and then its
	// bone pairs start in cluster_skin, and how many there are of each. After the pairs comes
	// how the error grows with the difference between the bones of each, as float bits.
	static constexpr int SKIN_STRIDE = 6;
	// Per bone pair: both bones, sphere around where they meet (center, radius), reach.
	static constexpr int PAIR_STRIDE = 7;

	struct CameraState {
		Vector3 position; // In mesh space.
		float pixels_per_unit = 1.0f; // 0.5 * viewport height * projection[1][1].
		bool orthogonal = false;
		float error_pixels = 1.0f; // Largest allowed screen-space error.
	};

	// Where the bones have moved a skinned mesh, and how much that can add to the errors.
	struct Pose {
		LocalVector<Transform3D> bones; // From the bind pose, in mesh space.
		LocalVector<float> stretch; // Per bone: the most it lengthens anything.
		LocalVector<float> spread; // Per bone pair: how far it pulls the surface apart, over its reach.
		LocalVector<float> turn; // Per bone pair: how much the transforms of the two differ.
	};

private:
	Array arrays; // Vertex arrays (Mesh::ARRAY_*), no index array.
	PackedInt32Array cluster_indices;
	PackedInt32Array cluster_ranges;
	PackedFloat32Array cluster_lod;
	PackedFloat32Array cluster_cull;
	PackedInt32Array cluster_skin;
	PackedFloat32Array bone_pairs;
	int bone_count = 0; // 0 if this isn't skinned, or its arrays don't fit together.
	int level_count = 0;
	int source_triangle_count = 0;
	int root_triangle_count = 0;
	AABB aabb;
	Ref<Material> material;
	Ref<VirtualGeometryPages> pages; // Built when first needed, or from the file.
	bool pages_failed = false;
	Ref<VirtualMeshPages> pages_resource;
	// Without arrays the clusters come from the file, with ranges inside the
	// pages. These are put together when something asks for them.
	mutable bool restored = false;
	mutable Array restored_arrays;
	mutable PackedInt32Array restored_ranges;
	mutable PackedInt32Array restored_indices;
	mutable Mutex pages_mutex; // Nodes can be set up on several threads.

	void _clusters_changed();
	void _pages_changed();
	void _restore() const;
	bool _saves_pages_only() const;
	_FORCE_INLINE_ static bool _error_acceptable(const float *p_sphere, const CameraState &p_camera);
	bool _posed_error_acceptable(const float *p_sphere, const int32_t *p_skin, const CameraState &p_camera, const Pose &p_pose) const;

protected:
	static void _bind_methods();
	void _validate_property(PropertyInfo &p_property) const;

public:
	// Vertices at one of p_seam_positions never move or disappear, so other
	// surfaces that share them stay connected whatever cut each of them is at.
	// p_preserve_area grows leaves and the like as others disappear.
	Error create_from_arrays(const Array &p_arrays, const PackedVector3Array &p_seam_positions = PackedVector3Array(), bool p_preserve_area = false);
	// Positions used by more than one of the given vertex arrays.
	static PackedVector3Array find_seam_positions(const Vector<PackedVector3Array> &p_surfaces);
	Error create_from_mesh(const Ref<Mesh> &p_mesh, int p_surface = 0, bool p_preserve_area = false);

	void set_arrays(const Array &p_arrays);
	Array get_arrays() const;
	void set_cluster_indices(const PackedInt32Array &p_indices);
	PackedInt32Array get_cluster_indices() const;
	void set_cluster_ranges(const PackedInt32Array &p_ranges);
	PackedInt32Array get_cluster_ranges() const;
	void set_cluster_lod(const PackedFloat32Array &p_lod);
	PackedFloat32Array get_cluster_lod() const;
	void set_cluster_cull(const PackedFloat32Array &p_cull);
	PackedFloat32Array get_cluster_cull() const;
	void set_cluster_skin(const PackedInt32Array &p_skin);
	PackedInt32Array get_cluster_skin() const;
	void set_bone_pairs(const PackedFloat32Array &p_pairs);
	PackedFloat32Array get_bone_pairs() const;
	void set_level_count(int p_count);
	int get_level_count() const;
	void set_source_triangle_count(int p_count);
	int get_source_triangle_count() const;
	void set_root_triangle_count(int p_count);
	int get_root_triangle_count() const;
	void set_aabb(const AABB &p_aabb);
	AABB get_aabb() const;
	void set_material(const Ref<Material> &p_material);
	Ref<Material> get_material() const;

	// For streaming; null if the clusters can't be cut into pages.
	Ref<VirtualGeometryPages> get_pages();
	// False if the clusters are in a file and only the pages in use get loaded.
	bool is_in_memory() const { return !arrays.is_empty(); }
	// From now on, this resource is saved without the clusters, which are in the
	// file at p_path instead.
	Error save_pages(const String &p_path);
	void set_pages_resource(const Ref<VirtualMeshPages> &p_pages);
	Ref<VirtualMeshPages> get_pages_resource() const;

	int get_cluster_count() const;
	int get_vertex_count() const;
	bool is_empty() const;
	// Bones deform it, and how is known well enough to pick a cut for a pose.
	bool is_skinned() const { return bone_count > 0; }
	int get_bone_count() const { return bone_count; } // That a pose needs at least.
	// How many bones the clusters refer to; 0 if anything about them is missing or wrong.
	static int count_bones(int p_cluster_count, const PackedInt32Array &p_skin, const PackedFloat32Array &p_pairs);
	// Fills in the rest of r_pose from its bones. False if there are too few of them.
	bool measure_pose(Pose &r_pose) const;

	// Appends the clusters of the cut for p_camera; returns its triangle count.
	// Without a pose, a skinned mesh is in its bind pose.
	uint32_t select_clusters(const CameraState &p_camera, LocalVector<uint32_t> &r_clusters, const Pose *p_pose = nullptr) const;
	// Script/test helper: triangles in the cut seen from p_position (mesh space).
	int get_cut_triangle_count(const Vector3 &p_position, float p_pixels_per_unit, float p_error_pixels) const;
	// Script/test helper: index buffer of that cut.
	PackedInt32Array get_cut_indices(const Vector3 &p_position, float p_pixels_per_unit, float p_error_pixels) const;
	// Script/debug helper: cluster ids of that cut.
	PackedInt32Array get_cut_clusters(const Vector3 &p_position, float p_pixels_per_unit, float p_error_pixels) const;
	// Writes the indices of p_clusters into r_out as uint16 or uint32.
	void write_cut_indices(const LocalVector<uint32_t> &p_clusters, bool p_index_16, Vector<uint8_t> &r_out) const;
};
