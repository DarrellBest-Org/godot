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

#include "virtual_mesh.h"

#include "core/templates/safe_refcount.h"
#include "scene/3d/visual_instance_3d.h"

class Camera3D;

// Draws many copies of one VirtualMesh, each with its own cut of the cluster
// hierarchy, picked on the GPU every frame. Compute passes test every
// (instance, cluster) pair (LOD, then the camera frustum), raise the allowed
// error if the cut would not fit triangle_budget, pack the chosen
// clusters' indices into one shared index pool and writes one indirect draw
// per instance: one vertex buffer and one multi-draw for all of them.
// Needs RD::SUPPORTS_MULTI_DRAW_INDIRECT_FIRST_INSTANCE (Vulkan or Metal);
// elsewhere every instance is drawn at the root (coarsest) cut.
class VirtualMultiMeshInstance3D : public GeometryInstance3D {
	GDCLASS(VirtualMultiMeshInstance3D, GeometryInstance3D);

public:
	// Render-thread state; only touched by render-thread callbacks.
	struct GPUState;

	// Filled on the render thread when stats are on (a readback that stalls).
	struct Stats {
		SafeNumeric<uint32_t> triangles;
		SafeNumeric<uint32_t> clusters;
		SafeNumeric<uint32_t> error_bits; // A float.
	};

private:
	Ref<VirtualMesh> virtual_mesh;
	Vector<Transform3D> instance_transforms;
	float lod_error_pixels = 1.0f;
	bool frustum_culling = true;
	int triangle_budget = 4000000;
	bool stats_enabled = false;

	RID mesh;
	RID multimesh;
	bool gpu = false;
	GPUState *gpu_state = nullptr;
	PackedByteArray frame_data;

	void _virtual_mesh_changed();
	void _rebuild();
	void _free();
	void _upload_transforms();
	void _frame_pre_draw();
	void _queue_cut(const Camera3D *p_camera, bool p_single_view);

protected:
	void _notification(int p_what);
	static void _bind_methods();

public:
	void set_virtual_mesh(const Ref<VirtualMesh> &p_mesh);
	Ref<VirtualMesh> get_virtual_mesh() const;
	void set_instance_transforms(const TypedArray<Transform3D> &p_transforms);
	TypedArray<Transform3D> get_instance_transforms() const;
	void set_lod_error_pixels(float p_pixels);
	float get_lod_error_pixels() const;
	void set_frustum_culling(bool p_enabled);
	bool is_frustum_culling_enabled() const;
	void set_triangle_budget(int p_triangles);
	int get_triangle_budget() const;
	void set_stats_enabled(bool p_enabled);
	bool is_stats_enabled() const;

	bool is_gpu_driven() const;
	int get_drawn_triangle_count() const;
	int get_drawn_cluster_count() const;
	// Error the last cut was made with: above lod_error_pixels when over budget.
	float get_drawn_error_pixels() const;

	virtual AABB get_aabb() const override;

	VirtualMultiMeshInstance3D();
	~VirtualMultiMeshInstance3D();
};
