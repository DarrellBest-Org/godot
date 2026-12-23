/**************************************************************************/
/*  virtual_multi_mesh_instance_3d.h                                      */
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

#include "virtual_geometry_culler.h"
#include "virtual_mesh.h"

#include "scene/3d/visual_instance_3d.h"

class Skeleton3D;
class Skin;
class Viewport;

// Draws many copies of one VirtualMesh, each with its own cut of the cluster
// hierarchy, picked on the GPU every frame (see VirtualGeometryCuller): one
// vertex buffer, one index pool and one multi-draw for all of them. The camera
// skips clusters outside its view or behind others; shadows, probes and other
// cameras draw the whole cut.
// Copies of a skinned mesh each have their own pose. The culler bounds what the
// bones do to each cluster, and the vertex shader moves only the vertices that are
// drawn (Forward+ only; elsewhere they stay in the bind pose).
// Needs RD::SUPPORTS_MULTI_DRAW_INDIRECT_FIRST_INSTANCE (Vulkan or Metal);
// elsewhere every instance is drawn at the root (coarsest) cut.
class VirtualMultiMeshInstance3D : public GeometryInstance3D {
	GDCLASS(VirtualMultiMeshInstance3D, GeometryInstance3D);

private:
	Ref<VirtualMesh> virtual_mesh;
	Vector<Transform3D> instance_transforms;
	float lod_error_pixels = 1.0f;
	bool frustum_culling = true;
	bool occlusion_culling = true;
	int triangle_budget = 4000000;
	bool stats_enabled = false;
	int streaming_memory_mb = 0;

	RID mesh;
	RID multimesh;
	bool gpu = false;
	uint64_t geometry_memory = 0; // Vertices and clusters, in bytes.
	int page_count = 0; // 0 without streaming.
	uint32_t page_size = 0; // In bytes.
	VirtualGeometryCuller::Cut *gpu_cut = nullptr; // Used on the render thread.
	VirtualGeometryCuller::PushConstant push;
	PackedByteArray frame_data;

	bool posed = false; // The GPU gets the poses.
	LocalVector<VirtualMesh::Pose> poses; // One per instance if the mesh is skinned.
	LocalVector<AABB> pose_bounds; // Of each pose, in mesh space.
	LocalVector<AABB> bone_bounds; // Of the vertices each bone moves, in the bind pose.
	uint32_t vertex_skin_stride = 0; // In vec4.
	uint32_t poses_size = 0; // Two sets of all poses, in vec4. The vertices come after them.
	uint32_t pose_stride = 0; // In vec4.
	uint32_t pose_set = 0; // The one of two that holds the last poses.
	bool pose_sets_empty = false; // Neither has been written yet.
	bool poses_changed = false;
	bool transforms_changed = false;

	void _virtual_mesh_changed();
	void _rebuild();
	void _build(const VirtualGeometryCuller::Cut *p_previous);
	void _free();
	uint32_t _pick_max_slot_count(const Ref<VirtualGeometryPages> &p_pages) const;
	void _create_paged_surface(const VirtualGeometryPages &p_pages, uint32_t p_slot_count, const PackedInt32Array &p_indices);
	void _upload_transforms();
	void _reset_poses();
	bool _set_pose(int p_instance, VirtualMesh::Pose &p_pose);
	void _upload_poses();
	void _frame_pre_draw();
	void _queue_cut(const Viewport *p_viewport);

protected:
	void _notification(int p_what);
	static void _bind_methods();

public:
	void set_virtual_mesh(const Ref<VirtualMesh> &p_mesh);
	Ref<VirtualMesh> get_virtual_mesh() const;
	void set_instance_transforms(const TypedArray<Transform3D> &p_transforms);
	TypedArray<Transform3D> get_instance_transforms() const;
	// 12 floats for each bone of the skin, the rows of its transform from the bind pose.
	void set_instance_pose(int p_instance, const PackedFloat32Array &p_bones);
	// The pose p_skeleton has now. Without a skin, one is made from its rest pose.
	void set_instance_pose_from_skeleton(int p_instance, const Skeleton3D *p_skeleton, const Ref<Skin> &p_skin = Ref<Skin>());
	void set_lod_error_pixels(float p_pixels);
	float get_lod_error_pixels() const;
	void set_frustum_culling(bool p_enabled);
	bool is_frustum_culling_enabled() const;
	void set_occlusion_culling(bool p_enabled);
	bool is_occlusion_culling_enabled() const;
	void set_triangle_budget(int p_triangles);
	int get_triangle_budget() const;
	void set_stats_enabled(bool p_enabled);
	bool is_stats_enabled() const;
	void set_streaming_memory_mb(int p_megabytes);
	int get_streaming_memory_mb() const;

	bool is_gpu_driven() const;
	int get_drawn_triangle_count() const;
	// The whole cut, before anything is culled from the camera's view.
	int get_cut_triangle_count() const;
	int get_cut_cluster_count() const;
	// Error the last cut was made with: above lod_error_pixels when over budget.
	float get_drawn_error_pixels() const;
	// In bytes, without the pool of triangle_budget.
	int64_t get_geometry_memory() const;
	// Of all nodes together, in bytes: what the budget in the project settings limits.
	static Dictionary get_memory_usage();
	int get_page_count() const;
	int get_loaded_page_count() const;
	bool is_detail_loaded() const;

	virtual AABB get_aabb() const override;

	VirtualMultiMeshInstance3D();
	~VirtualMultiMeshInstance3D();
};
