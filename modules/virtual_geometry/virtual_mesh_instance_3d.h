/**************************************************************************/
/*  virtual_mesh_instance_3d.h                                            */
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

#include "scene/3d/visual_instance_3d.h"

class Camera3D;

// Draws a VirtualMesh. Each frame it picks the cut of the cluster hierarchy
// whose error projects to at most lod_error_pixels on the current camera, and
// writes only those triangles into the surface's index buffer: near parts get
// source detail, far parts get coarse clusters, and the seams between them
// stay closed. The cut is shared by every pass that draws the instance
// (shadows included), and is computed on the CPU (the GPU path is the next
// step; see the class reference).
class VirtualMeshInstance3D : public GeometryInstance3D {
	GDCLASS(VirtualMeshInstance3D, GeometryInstance3D);

	Ref<VirtualMesh> virtual_mesh;
	RID mesh;
	bool index_16 = false;
	float lod_error_pixels = 1.0f;
	bool freeze_cut = false;

	LocalVector<uint32_t> cut;
	LocalVector<uint32_t> previous_cut;
	Vector<uint8_t> index_bytes;
	int drawn_triangle_count = 0;
	int drawn_cluster_count = 0;
	uint64_t cut_changes = 0;

	void _virtual_mesh_changed();
	void _rebuild();
	void _free_mesh();
	void _upload_cut();

protected:
	void _notification(int p_what);
	static void _bind_methods();

public:
	void set_virtual_mesh(const Ref<VirtualMesh> &p_mesh);
	Ref<VirtualMesh> get_virtual_mesh() const;
	void set_lod_error_pixels(float p_pixels);
	float get_lod_error_pixels() const;
	void set_freeze_cut(bool p_freeze);
	bool is_cut_frozen() const;

	// Picks the cut for p_camera now (normally done every frame).
	void update_cut_for_camera(const Camera3D *p_camera);

	int get_drawn_triangle_count() const;
	int get_drawn_cluster_count() const;
	int get_cut_change_count() const;

	virtual AABB get_aabb() const override;

	VirtualMeshInstance3D();
	~VirtualMeshInstance3D();
};
