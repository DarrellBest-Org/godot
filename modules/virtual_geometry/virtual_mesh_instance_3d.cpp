/**************************************************************************/
/*  virtual_mesh_instance_3d.cpp                                          */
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

#include "virtual_mesh_instance_3d.h"

#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "scene/3d/camera_3d.h"
#include "scene/main/viewport.h"
#include "scene/resources/material.h"
#include "scene/resources/mesh.h"
#include "servers/rendering/rendering_server.h"

void VirtualMeshInstance3D::_free_mesh() {
	if (mesh.is_valid()) {
		set_base(RID());
		RS::get_singleton()->free_rid(mesh);
		mesh = RID();
	}
	cut.clear();
	previous_cut.clear();
	drawn_triangle_count = 0;
	drawn_cluster_count = 0;
}

void VirtualMeshInstance3D::_rebuild() {
	_free_mesh();
	if (virtual_mesh.is_null() || virtual_mesh->is_empty()) {
		update_gizmos();
		return;
	}

	// The surface holds every vertex and an index buffer big enough for the
	// finest cut (the source triangles); each cut fills a prefix of it.
	Array arrays = virtual_mesh->get_arrays().duplicate();
	if (arrays.size() != Mesh::ARRAY_MAX) {
		return; // The file can't be read.
	}
	const int vertex_count = virtual_mesh->get_vertex_count();
	index_16 = vertex_count <= (1 << 16);

	VirtualMesh::CameraState far;
	far.pixels_per_unit = 0.0f; // Every finite error is acceptable: the root cut.
	virtual_mesh->select_clusters(far, cut);
	const PackedInt32Array root = virtual_mesh->get_cut_indices(Vector3(), 0.0f, 1.0f);

	PackedInt32Array indices;
	indices.resize(virtual_mesh->get_source_triangle_count() * 3);
	ERR_FAIL_COND(indices.size() < root.size());
	int32_t *w = indices.ptrw();
	memset(w, 0, sizeof(int32_t) * indices.size());
	memcpy(w, root.ptr(), sizeof(int32_t) * root.size());
	arrays[Mesh::ARRAY_INDEX] = indices;

	mesh = RS::get_singleton()->mesh_create();
	RS::get_singleton()->mesh_add_surface_from_arrays(mesh, RSE::PRIMITIVE_TRIANGLES, arrays);
	const Ref<Material> material = virtual_mesh->get_material();
	if (material.is_valid()) {
		RS::get_singleton()->mesh_surface_set_material(mesh, 0, material->get_rid());
	}
	RS::get_singleton()->mesh_surface_set_index_draw_count(mesh, 0, root.size());
	set_base(mesh);

	previous_cut = cut;
	drawn_cluster_count = cut.size();
	drawn_triangle_count = root.size() / 3;
	update_gizmos();
}

void VirtualMeshInstance3D::_virtual_mesh_changed() {
	_rebuild();
}

void VirtualMeshInstance3D::_upload_cut() {
	virtual_mesh->write_cut_indices(cut, index_16, index_bytes);
	if (index_bytes.is_empty()) {
		return;
	}
	RS::get_singleton()->mesh_surface_update_index_region(mesh, 0, 0, index_bytes);
	RS::get_singleton()->mesh_surface_set_index_draw_count(mesh, 0, index_bytes.size() / (index_16 ? 2 : 4));
	cut_changes++;
}

void VirtualMeshInstance3D::update_cut_for_camera(const Camera3D *p_camera) {
	if (mesh.is_null() || p_camera == nullptr || freeze_cut) {
		return;
	}
	const Viewport *viewport = p_camera->get_viewport();
	ERR_FAIL_NULL(viewport);
	const Projection projection = p_camera->get_camera_projection();

	VirtualMesh::CameraState camera;
	// Pixels per mesh unit at distance 1 (perspective) or anywhere (orthogonal),
	// read from the projection so every keep-aspect mode and frustum offset works.
	camera.pixels_per_unit = 0.5f * viewport->get_visible_rect().size.y * viewport->get_stretch_transform().get_scale().y * projection.columns[1][1];
	camera.orthogonal = projection.is_orthogonal();
	camera.error_pixels = lod_error_pixels;
	// Mesh space: uniform scale cancels out of error / distance.
	const Transform3D to_local = get_global_transform().affine_inverse();
	camera.position = to_local.xform(p_camera->get_global_position());
	if (camera.orthogonal) {
		camera.pixels_per_unit /= MAX(to_local.basis.get_scale().length() / Math::SQRT3, (real_t)CMP_EPSILON);
	}

	cut.clear();
	drawn_triangle_count = virtual_mesh->select_clusters(camera, cut);
	drawn_cluster_count = cut.size();
	if (cut.size() == previous_cut.size() && (cut.is_empty() || memcmp(cut.ptr(), previous_cut.ptr(), sizeof(uint32_t) * cut.size()) == 0)) {
		return;
	}
	previous_cut = cut;
	_upload_cut();
}

void VirtualMeshInstance3D::_notification(int p_what) {
	switch (p_what) {
		case NOTIFICATION_ENTER_TREE: {
			set_process_internal(true);
		} break;
		case NOTIFICATION_EXIT_TREE: {
			set_process_internal(false);
		} break;
		case NOTIFICATION_INTERNAL_PROCESS: {
			if (!is_visible_in_tree()) {
				return;
			}
			update_cut_for_camera(get_viewport()->get_camera_3d());
		} break;
	}
}

void VirtualMeshInstance3D::set_virtual_mesh(const Ref<VirtualMesh> &p_mesh) {
	if (virtual_mesh == p_mesh) {
		return;
	}
	if (virtual_mesh.is_valid()) {
		virtual_mesh->disconnect_changed(callable_mp(this, &VirtualMeshInstance3D::_virtual_mesh_changed));
	}
	virtual_mesh = p_mesh;
	if (virtual_mesh.is_valid()) {
		virtual_mesh->connect_changed(callable_mp(this, &VirtualMeshInstance3D::_virtual_mesh_changed));
	}
	_rebuild();
}

Ref<VirtualMesh> VirtualMeshInstance3D::get_virtual_mesh() const {
	return virtual_mesh;
}

void VirtualMeshInstance3D::set_lod_error_pixels(float p_pixels) {
	lod_error_pixels = MAX(p_pixels, 0.01f);
}

float VirtualMeshInstance3D::get_lod_error_pixels() const {
	return lod_error_pixels;
}

void VirtualMeshInstance3D::set_freeze_cut(bool p_freeze) {
	freeze_cut = p_freeze;
}

bool VirtualMeshInstance3D::is_cut_frozen() const {
	return freeze_cut;
}

int VirtualMeshInstance3D::get_drawn_triangle_count() const {
	return drawn_triangle_count;
}

int VirtualMeshInstance3D::get_drawn_cluster_count() const {
	return drawn_cluster_count;
}

int VirtualMeshInstance3D::get_cut_change_count() const {
	return int(cut_changes);
}

AABB VirtualMeshInstance3D::get_aabb() const {
	if (virtual_mesh.is_valid()) {
		return virtual_mesh->get_aabb();
	}
	return AABB();
}

void VirtualMeshInstance3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_virtual_mesh", "mesh"), &VirtualMeshInstance3D::set_virtual_mesh);
	ClassDB::bind_method(D_METHOD("get_virtual_mesh"), &VirtualMeshInstance3D::get_virtual_mesh);
	ClassDB::bind_method(D_METHOD("set_lod_error_pixels", "pixels"), &VirtualMeshInstance3D::set_lod_error_pixels);
	ClassDB::bind_method(D_METHOD("get_lod_error_pixels"), &VirtualMeshInstance3D::get_lod_error_pixels);
	ClassDB::bind_method(D_METHOD("set_freeze_cut", "freeze"), &VirtualMeshInstance3D::set_freeze_cut);
	ClassDB::bind_method(D_METHOD("is_cut_frozen"), &VirtualMeshInstance3D::is_cut_frozen);
	ClassDB::bind_method(D_METHOD("update_cut_for_camera", "camera"), &VirtualMeshInstance3D::update_cut_for_camera);
	ClassDB::bind_method(D_METHOD("get_drawn_triangle_count"), &VirtualMeshInstance3D::get_drawn_triangle_count);
	ClassDB::bind_method(D_METHOD("get_drawn_cluster_count"), &VirtualMeshInstance3D::get_drawn_cluster_count);
	ClassDB::bind_method(D_METHOD("get_cut_change_count"), &VirtualMeshInstance3D::get_cut_change_count);

	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "virtual_mesh", PROPERTY_HINT_RESOURCE_TYPE, "VirtualMesh"), "set_virtual_mesh", "get_virtual_mesh");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "lod_error_pixels", PROPERTY_HINT_RANGE, "0.01,32,0.01,or_greater,suffix:px"), "set_lod_error_pixels", "get_lod_error_pixels");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "freeze_cut"), "set_freeze_cut", "is_cut_frozen");
}

VirtualMeshInstance3D::VirtualMeshInstance3D() {
}

VirtualMeshInstance3D::~VirtualMeshInstance3D() {
	if (virtual_mesh.is_valid()) {
		virtual_mesh->disconnect_changed(callable_mp(this, &VirtualMeshInstance3D::_virtual_mesh_changed));
	}
	_free_mesh();
}
