/**************************************************************************/
/*  virtual_mesh.cpp                                                      */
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

#include "virtual_mesh.h"

#include "virtual_geometry_builder.h"

#include "core/io/resource_saver.h"
#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"
#include "scene/resources/material.h"
#include "scene/resources/mesh.h"

#include <cfloat>

Error VirtualMesh::create_from_arrays(const Array &p_arrays, const PackedVector3Array &p_seam_positions) {
	ERR_FAIL_COND_V(p_arrays.size() != Mesh::ARRAY_MAX, ERR_INVALID_PARAMETER);
	ERR_FAIL_COND_V_MSG(p_arrays[Mesh::ARRAY_VERTEX].get_type() != Variant::PACKED_VECTOR3_ARRAY, ERR_INVALID_PARAMETER, "VirtualMesh needs a PackedVector3Array of vertices.");
	ERR_FAIL_COND_V_MSG(p_arrays[Mesh::ARRAY_BONES].get_type() != Variant::NIL, ERR_UNAVAILABLE, "Skinned meshes are not supported by VirtualMesh yet.");

	const PackedVector3Array vertices = p_arrays[Mesh::ARRAY_VERTEX];
	ERR_FAIL_COND_V(vertices.is_empty(), ERR_INVALID_PARAMETER);
	PackedVector3Array normals;
	if (p_arrays[Mesh::ARRAY_NORMAL].get_type() == Variant::PACKED_VECTOR3_ARRAY) {
		normals = p_arrays[Mesh::ARRAY_NORMAL];
		ERR_FAIL_COND_V(normals.size() != vertices.size(), ERR_INVALID_PARAMETER);
	}
	PackedVector2Array uvs;
	if (p_arrays[Mesh::ARRAY_TEX_UV].get_type() == Variant::PACKED_VECTOR2_ARRAY) {
		uvs = p_arrays[Mesh::ARRAY_TEX_UV];
		ERR_FAIL_COND_V(uvs.size() != vertices.size(), ERR_INVALID_PARAMETER);
	}

	LocalVector<uint32_t> indices;
	if (p_arrays[Mesh::ARRAY_INDEX].get_type() == Variant::PACKED_INT32_ARRAY) {
		const PackedInt32Array src = p_arrays[Mesh::ARRAY_INDEX];
		indices.resize(src.size());
		for (int i = 0; i < src.size(); i++) {
			ERR_FAIL_COND_V(src[i] < 0 || src[i] >= vertices.size(), ERR_INVALID_PARAMETER);
			indices[i] = src[i];
		}
	} else {
		indices.resize(vertices.size());
		for (uint32_t i = 0; i < indices.size(); i++) {
			indices[i] = i;
		}
	}
	ERR_FAIL_COND_V_MSG(indices.is_empty() || indices.size() % 3 != 0, ERR_INVALID_PARAMETER, "VirtualMesh needs a triangle list.");

	LocalVector<uint8_t> locked;
	if (!p_seam_positions.is_empty()) {
		HashSet<Vector3> seam;
		seam.reserve(p_seam_positions.size());
		for (const Vector3 &position : p_seam_positions) {
			seam.insert(position);
		}
		locked.resize(vertices.size());
		for (int i = 0; i < vertices.size(); i++) {
			locked[i] = seam.has(vertices[i]) ? 1 : 0;
		}
	}

	VirtualGeometryBuilder::Result result;
	const bool ok = VirtualGeometryBuilder::build(vertices.ptr(), vertices.size(), normals.is_empty() ? nullptr : normals.ptr(), uvs.is_empty() ? nullptr : uvs.ptr(), indices.ptr(), indices.size(), VirtualGeometryBuilder::Settings(), result, locked.is_empty() ? nullptr : locked.ptr());
	ERR_FAIL_COND_V(!ok, ERR_CANT_CREATE);

	arrays = p_arrays.duplicate();
	arrays[Mesh::ARRAY_INDEX] = Variant();
	restored = false;

	cluster_indices.resize(result.indices.size());
	int32_t *ci = cluster_indices.ptrw();
	for (uint32_t i = 0; i < result.indices.size(); i++) {
		ci[i] = int32_t(result.indices[i]);
	}

	const uint32_t count = result.clusters.size();
	cluster_ranges.resize(count * RANGE_STRIDE);
	cluster_lod.resize(count * LOD_STRIDE);
	cluster_cull.resize(count * CULL_STRIDE);
	int32_t *r = cluster_ranges.ptrw();
	float *l = cluster_lod.ptrw();
	float *c = cluster_cull.ptrw();
	for (uint32_t i = 0; i < count; i++) {
		const VirtualGeometryBuilder::Cluster &cl = result.clusters[i];
		r[i * RANGE_STRIDE + 0] = cl.index_offset;
		r[i * RANGE_STRIDE + 1] = cl.index_count;
		r[i * RANGE_STRIDE + 2] = cl.level;
		float *lod = &l[i * LOD_STRIDE];
		lod[0] = cl.self.center.x;
		lod[1] = cl.self.center.y;
		lod[2] = cl.self.center.z;
		lod[3] = cl.self.radius;
		lod[4] = cl.self.error;
		lod[5] = cl.parent.center.x;
		lod[6] = cl.parent.center.y;
		lod[7] = cl.parent.center.z;
		lod[8] = cl.parent.radius;
		lod[9] = cl.parent.error;
		float *cull = &c[i * CULL_STRIDE];
		cull[0] = cl.cull_center.x;
		cull[1] = cl.cull_center.y;
		cull[2] = cl.cull_center.z;
		cull[3] = cl.cull_radius;
		cull[4] = cl.cone_axis.x;
		cull[5] = cl.cone_axis.y;
		cull[6] = cl.cone_axis.z;
		cull[7] = cl.cone_cutoff;
	}
	level_count = result.level_count;
	source_triangle_count = result.source_triangles;
	root_triangle_count = result.root_triangles;

	aabb = AABB(vertices[0], Vector3());
	for (const Vector3 &v : vertices) {
		aabb.expand_to(v);
	}
	_clusters_changed();
	return OK;
}

PackedVector3Array VirtualMesh::find_seam_positions(const Vector<PackedVector3Array> &p_surfaces) {
	constexpr int SEAM = -1;
	PackedVector3Array seam;
	HashMap<Vector3, int> surface_at;
	for (int i = 0; i < p_surfaces.size(); i++) {
		for (const Vector3 &position : p_surfaces[i]) {
			HashMap<Vector3, int>::Iterator it = surface_at.find(position);
			if (!it) {
				surface_at.insert(position, i);
			} else if (it->value != i && it->value != SEAM) {
				it->value = SEAM;
				seam.push_back(position);
			}
		}
	}
	return seam;
}

Error VirtualMesh::create_from_mesh(const Ref<Mesh> &p_mesh, int p_surface) {
	ERR_FAIL_COND_V(p_mesh.is_null(), ERR_INVALID_PARAMETER);
	ERR_FAIL_INDEX_V(p_surface, p_mesh->get_surface_count(), ERR_INVALID_PARAMETER);
	ERR_FAIL_COND_V_MSG(p_mesh->surface_get_primitive_type(p_surface) != Mesh::PRIMITIVE_TRIANGLES, ERR_INVALID_PARAMETER, "VirtualMesh needs a triangle surface.");
	Vector<PackedVector3Array> surfaces;
	if (p_mesh->get_surface_count() > 1) {
		for (int i = 0; i < p_mesh->get_surface_count(); i++) {
			surfaces.push_back(p_mesh->surface_get_arrays(i)[Mesh::ARRAY_VERTEX]);
		}
	}
	const Error err = create_from_arrays(p_mesh->surface_get_arrays(p_surface), find_seam_positions(surfaces));
	if (err == OK) {
		material = p_mesh->surface_get_material(p_surface);
	}
	return err;
}

bool VirtualMesh::_error_acceptable(const float *p_sphere, const CameraState &p_camera) {
	const float error = p_sphere[4];
	if (error == FLT_MAX) {
		return false;
	}
	if (p_camera.orthogonal) {
		return error * p_camera.pixels_per_unit <= p_camera.error_pixels;
	}
	const Vector3 center(p_sphere[0], p_sphere[1], p_sphere[2]);
	// Nearest point of the sphere: the error can't project larger than this.
	const float distance = MAX(p_camera.position.distance_to(center) - p_sphere[3], 1e-6f);
	return error * p_camera.pixels_per_unit <= p_camera.error_pixels * distance;
}

uint32_t VirtualMesh::select_clusters(const CameraState &p_camera, LocalVector<uint32_t> &r_clusters) const {
	const int count = get_cluster_count();
	const float *lod = cluster_lod.ptr();
	const int32_t *ranges = cluster_ranges.ptr();
	uint32_t triangles = 0;
	for (int i = 0; i < count; i++) {
		const float *l = &lod[i * LOD_STRIDE];
		// Draw a cluster when its own error is small enough on screen and its
		// parent's is not. Errors and spheres grow up the DAG, so exactly one
		// cluster on every path from a source triangle to a root passes.
		if (_error_acceptable(l, p_camera) && !_error_acceptable(l + 5, p_camera)) {
			r_clusters.push_back(i);
			triangles += ranges[i * RANGE_STRIDE + 1] / 3;
		}
	}
	return triangles;
}

void VirtualMesh::write_cut_indices(const LocalVector<uint32_t> &p_clusters, bool p_index_16, Vector<uint8_t> &r_out) const {
	const PackedInt32Array all_ranges = get_cluster_ranges();
	const PackedInt32Array all_indices = get_cluster_indices();
	const int32_t *ranges = all_ranges.ptr();
	const int32_t *src = all_indices.ptr();
	uint32_t index_count = 0;
	r_out.clear();
	if (all_indices.is_empty() || all_ranges.is_empty()) {
		return; // The file can't be read.
	}
	for (uint32_t c : p_clusters) {
		index_count += ranges[c * RANGE_STRIDE + 1];
	}
	r_out.resize(index_count * (p_index_16 ? 2 : 4));
	uint32_t at = 0;
	if (p_index_16) {
		uint16_t *dst = reinterpret_cast<uint16_t *>(r_out.ptrw());
		for (uint32_t c : p_clusters) {
			const int32_t *s = src + ranges[c * RANGE_STRIDE];
			const int32_t n = ranges[c * RANGE_STRIDE + 1];
			for (int32_t k = 0; k < n; k++) {
				dst[at++] = uint16_t(s[k]);
			}
		}
	} else {
		uint32_t *dst = reinterpret_cast<uint32_t *>(r_out.ptrw());
		for (uint32_t c : p_clusters) {
			memcpy(dst + at, src + ranges[c * RANGE_STRIDE], sizeof(uint32_t) * ranges[c * RANGE_STRIDE + 1]);
			at += ranges[c * RANGE_STRIDE + 1];
		}
	}
}

int VirtualMesh::get_cut_triangle_count(const Vector3 &p_position, float p_pixels_per_unit, float p_error_pixels) const {
	CameraState camera;
	camera.position = p_position;
	camera.pixels_per_unit = p_pixels_per_unit;
	camera.error_pixels = p_error_pixels;
	LocalVector<uint32_t> clusters;
	return select_clusters(camera, clusters);
}

PackedInt32Array VirtualMesh::get_cut_indices(const Vector3 &p_position, float p_pixels_per_unit, float p_error_pixels) const {
	CameraState camera;
	camera.position = p_position;
	camera.pixels_per_unit = p_pixels_per_unit;
	camera.error_pixels = p_error_pixels;
	LocalVector<uint32_t> clusters;
	select_clusters(camera, clusters);
	Vector<uint8_t> bytes;
	write_cut_indices(clusters, false, bytes);
	PackedInt32Array out;
	out.resize(bytes.size() / 4);
	if (!bytes.is_empty()) {
		memcpy(out.ptrw(), bytes.ptr(), bytes.size());
	}
	return out;
}

PackedInt32Array VirtualMesh::get_cut_clusters(const Vector3 &p_position, float p_pixels_per_unit, float p_error_pixels) const {
	CameraState camera;
	camera.position = p_position;
	camera.pixels_per_unit = p_pixels_per_unit;
	camera.error_pixels = p_error_pixels;
	LocalVector<uint32_t> clusters;
	select_clusters(camera, clusters);
	PackedInt32Array out;
	out.resize(clusters.size());
	for (uint32_t i = 0; i < clusters.size(); i++) {
		out.set(i, clusters[i]);
	}
	return out;
}

void VirtualMesh::_clusters_changed() {
	{
		MutexLock lock(pages_mutex);
		pages.unref();
		pages_failed = false;
	}
	if (is_in_memory() && pages_resource.is_valid()) {
		// The file holds other clusters.
		pages_resource->disconnect_changed(callable_mp(this, &VirtualMesh::_pages_changed));
		pages_resource.unref();
		notify_property_list_changed();
	}
	emit_changed();
}

Ref<VirtualGeometryPages> VirtualMesh::get_pages() {
	MutexLock lock(pages_mutex);
	if (pages.is_null() && !pages_failed && is_in_memory() && !is_empty()) {
		Ref<VirtualGeometryPages> built;
		built.instantiate();
		built->cluster_lod = cluster_lod;
		built->cluster_cull = cluster_cull;
		if (built->build_layout(cluster_lod, cluster_ranges, cluster_indices, get_vertex_count()) && built->build_vertices(arrays, get_vertex_count())) {
			pages = built;
		} else {
			pages_failed = true;
		}
	}
	return pages;
}

Error VirtualMesh::save_pages(const String &p_path) {
	ERR_FAIL_COND_V_MSG(!is_in_memory(), ERR_UNAVAILABLE, "The clusters of this VirtualMesh are in a file already.");
	Ref<VirtualMeshPages> resource;
	resource.instantiate();
	resource->set_pages(get_pages());
	ERR_FAIL_COND_V_MSG(resource->get_pages().is_null(), ERR_CANT_CREATE, "This VirtualMesh can't be cut into pages.");
	const Error err = ResourceSaver::save(resource, p_path);
	ERR_FAIL_COND_V(err != OK, err);
	const Ref<VirtualMeshPages> replaced = ResourceCache::get_ref(p_path);
	if (replaced.is_valid()) {
		replaced->reload_from_file();
	}
	// Not in the resource cache: this one can't be told apart from a loaded one there.
	resource->set_path_cache(p_path);
	if (pages_resource.is_valid()) {
		pages_resource->disconnect_changed(callable_mp(this, &VirtualMesh::_pages_changed));
	}
	pages_resource = resource;
	notify_property_list_changed();
	return OK;
}

void VirtualMesh::set_pages_resource(const Ref<VirtualMeshPages> &p_pages) {
	if (pages_resource == p_pages) {
		return;
	}
	if (pages_resource.is_valid()) {
		pages_resource->disconnect_changed(callable_mp(this, &VirtualMesh::_pages_changed));
	}
	pages_resource = p_pages;
	if (pages_resource.is_valid()) {
		pages_resource->connect_changed(callable_mp(this, &VirtualMesh::_pages_changed));
		arrays.clear(); // The file takes their place.
#ifdef TOOLS_ENABLED
		// The editor imported it again while the game runs. The resource cache doesn't
		// notice, and pages of the new file don't fit what was read from the old one.
		if (pages_resource->get_pages().is_valid() && pages_resource->get_pages()->is_file_replaced()) {
			callable_mp(static_cast<Resource *>(pages_resource.ptr()), &Resource::reload_from_file).call_deferred();
		}
#endif
	}
	_pages_changed();
	notify_property_list_changed();
}

Ref<VirtualMeshPages> VirtualMesh::get_pages_resource() const {
	return pages_resource;
}

void VirtualMesh::_pages_changed() {
	{
		MutexLock lock(pages_mutex);
		pages = pages_resource.is_valid() ? pages_resource->get_pages() : Ref<VirtualGeometryPages>();
		pages_failed = false;
		restored = false;
		restored_arrays = Array();
		restored_ranges.clear();
		restored_indices.clear();
		cluster_indices.clear();
		cluster_ranges = pages.is_valid() ? pages->cluster_ranges : PackedInt32Array();
		cluster_lod = pages.is_valid() ? pages->cluster_lod : PackedFloat32Array();
		cluster_cull = pages.is_valid() ? pages->cluster_cull : PackedFloat32Array();
	}
	emit_changed();
}

void VirtualMesh::_restore() const {
	MutexLock lock(pages_mutex);
	if (restored || is_in_memory() || pages.is_null()) {
		return;
	}
	restored = true; // Also if it fails: trying again would too.
	pages->restore(restored_arrays, restored_ranges, restored_indices);
}

bool VirtualMesh::_saves_pages_only() const {
	return pages_resource.is_valid() && !pages_resource->is_built_in();
}

void VirtualMesh::_validate_property(PropertyInfo &p_property) const {
	const bool in_pages = p_property.name == "arrays" || p_property.name.begins_with("cluster_");
	if ((in_pages && _saves_pages_only()) || (p_property.name == "pages" && !_saves_pages_only())) {
		p_property.usage &= ~PROPERTY_USAGE_STORAGE;
	}
}

void VirtualMesh::set_arrays(const Array &p_arrays) {
	arrays = p_arrays;
	_clusters_changed();
}

Array VirtualMesh::get_arrays() const {
	_restore();
	return is_in_memory() ? arrays : restored_arrays;
}

void VirtualMesh::set_cluster_indices(const PackedInt32Array &p_indices) {
	cluster_indices = p_indices;
	_clusters_changed();
}

PackedInt32Array VirtualMesh::get_cluster_indices() const {
	_restore();
	return is_in_memory() || !restored ? cluster_indices : restored_indices;
}

void VirtualMesh::set_cluster_ranges(const PackedInt32Array &p_ranges) {
	cluster_ranges = p_ranges;
	_clusters_changed();
}

PackedInt32Array VirtualMesh::get_cluster_ranges() const {
	_restore();
	return is_in_memory() || !restored ? cluster_ranges : restored_ranges;
}

void VirtualMesh::set_cluster_lod(const PackedFloat32Array &p_lod) {
	cluster_lod = p_lod;
	_clusters_changed();
}

PackedFloat32Array VirtualMesh::get_cluster_lod() const {
	return cluster_lod;
}

void VirtualMesh::set_cluster_cull(const PackedFloat32Array &p_cull) {
	cluster_cull = p_cull;
	_clusters_changed();
}

PackedFloat32Array VirtualMesh::get_cluster_cull() const {
	return cluster_cull;
}

void VirtualMesh::set_level_count(int p_count) {
	level_count = p_count;
}

int VirtualMesh::get_level_count() const {
	return level_count;
}

void VirtualMesh::set_source_triangle_count(int p_count) {
	source_triangle_count = p_count;
}

int VirtualMesh::get_source_triangle_count() const {
	return source_triangle_count;
}

void VirtualMesh::set_root_triangle_count(int p_count) {
	root_triangle_count = p_count;
}

int VirtualMesh::get_root_triangle_count() const {
	return root_triangle_count;
}

void VirtualMesh::set_aabb(const AABB &p_aabb) {
	aabb = p_aabb;
	emit_changed();
}

AABB VirtualMesh::get_aabb() const {
	return aabb;
}

void VirtualMesh::set_material(const Ref<Material> &p_material) {
	material = p_material;
	emit_changed();
}

Ref<Material> VirtualMesh::get_material() const {
	return material;
}

int VirtualMesh::get_cluster_count() const {
	// Each per-cluster array must agree; a resource with mismatched arrays draws nothing.
	const int count = cluster_ranges.size() / RANGE_STRIDE;
	if (cluster_lod.size() != count * LOD_STRIDE || cluster_cull.size() != count * CULL_STRIDE) {
		return 0;
	}
	return count;
}

int VirtualMesh::get_vertex_count() const {
	if (!is_in_memory()) {
		return pages.is_valid() ? pages->page_count * pages->page_vertices : 0;
	}
	if (arrays.size() != Mesh::ARRAY_MAX) {
		return 0;
	}
	const PackedVector3Array vertices = arrays[Mesh::ARRAY_VERTEX];
	return vertices.size();
}

bool VirtualMesh::is_empty() const {
	return get_cluster_count() == 0 || get_vertex_count() == 0;
}

void VirtualMesh::_bind_methods() {
	ClassDB::bind_method(D_METHOD("create_from_arrays", "arrays", "seam_positions"), &VirtualMesh::create_from_arrays, DEFVAL(PackedVector3Array()));
	ClassDB::bind_method(D_METHOD("create_from_mesh", "mesh", "surface"), &VirtualMesh::create_from_mesh, DEFVAL(0));

	ClassDB::bind_method(D_METHOD("set_arrays", "arrays"), &VirtualMesh::set_arrays);
	ClassDB::bind_method(D_METHOD("get_arrays"), &VirtualMesh::get_arrays);
	ClassDB::bind_method(D_METHOD("set_cluster_indices", "indices"), &VirtualMesh::set_cluster_indices);
	ClassDB::bind_method(D_METHOD("get_cluster_indices"), &VirtualMesh::get_cluster_indices);
	ClassDB::bind_method(D_METHOD("set_cluster_ranges", "ranges"), &VirtualMesh::set_cluster_ranges);
	ClassDB::bind_method(D_METHOD("get_cluster_ranges"), &VirtualMesh::get_cluster_ranges);
	ClassDB::bind_method(D_METHOD("set_cluster_lod", "lod"), &VirtualMesh::set_cluster_lod);
	ClassDB::bind_method(D_METHOD("get_cluster_lod"), &VirtualMesh::get_cluster_lod);
	ClassDB::bind_method(D_METHOD("set_cluster_cull", "cull"), &VirtualMesh::set_cluster_cull);
	ClassDB::bind_method(D_METHOD("get_cluster_cull"), &VirtualMesh::get_cluster_cull);
	ClassDB::bind_method(D_METHOD("set_level_count", "count"), &VirtualMesh::set_level_count);
	ClassDB::bind_method(D_METHOD("get_level_count"), &VirtualMesh::get_level_count);
	ClassDB::bind_method(D_METHOD("set_source_triangle_count", "count"), &VirtualMesh::set_source_triangle_count);
	ClassDB::bind_method(D_METHOD("get_source_triangle_count"), &VirtualMesh::get_source_triangle_count);
	ClassDB::bind_method(D_METHOD("set_root_triangle_count", "count"), &VirtualMesh::set_root_triangle_count);
	ClassDB::bind_method(D_METHOD("get_root_triangle_count"), &VirtualMesh::get_root_triangle_count);
	ClassDB::bind_method(D_METHOD("set_aabb", "aabb"), &VirtualMesh::set_aabb);
	ClassDB::bind_method(D_METHOD("get_aabb"), &VirtualMesh::get_aabb);
	ClassDB::bind_method(D_METHOD("set_material", "material"), &VirtualMesh::set_material);
	ClassDB::bind_method(D_METHOD("get_material"), &VirtualMesh::get_material);

	ClassDB::bind_method(D_METHOD("save_pages", "path"), &VirtualMesh::save_pages);
	ClassDB::bind_method(D_METHOD("set_pages", "pages"), &VirtualMesh::set_pages_resource);
	ClassDB::bind_method(D_METHOD("get_pages"), &VirtualMesh::get_pages_resource);

	ClassDB::bind_method(D_METHOD("get_cluster_count"), &VirtualMesh::get_cluster_count);
	ClassDB::bind_method(D_METHOD("get_vertex_count"), &VirtualMesh::get_vertex_count);
	ClassDB::bind_method(D_METHOD("get_cut_triangle_count", "camera_position", "pixels_per_unit", "error_pixels"), &VirtualMesh::get_cut_triangle_count);
	ClassDB::bind_method(D_METHOD("get_cut_clusters", "camera_position", "pixels_per_unit", "error_pixels"), &VirtualMesh::get_cut_clusters);
	ClassDB::bind_method(D_METHOD("get_cut_indices", "camera_position", "pixels_per_unit", "error_pixels"), &VirtualMesh::get_cut_indices);

	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "material", PROPERTY_HINT_RESOURCE_TYPE, "BaseMaterial3D,ShaderMaterial"), "set_material", "get_material");
	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "pages", PROPERTY_HINT_RESOURCE_TYPE, "VirtualMeshPages", PROPERTY_USAGE_NO_EDITOR | PROPERTY_USAGE_NEVER_DUPLICATE), "set_pages", "get_pages");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "arrays", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_arrays", "get_arrays");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_INT32_ARRAY, "cluster_indices", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_cluster_indices", "get_cluster_indices");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_INT32_ARRAY, "cluster_ranges", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_cluster_ranges", "get_cluster_ranges");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_FLOAT32_ARRAY, "cluster_lod", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_cluster_lod", "get_cluster_lod");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_FLOAT32_ARRAY, "cluster_cull", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_cluster_cull", "get_cluster_cull");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "level_count", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_level_count", "get_level_count");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "source_triangle_count", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_source_triangle_count", "get_source_triangle_count");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "root_triangle_count", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_root_triangle_count", "get_root_triangle_count");
	ADD_PROPERTY(PropertyInfo(Variant::AABB, "aabb", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_aabb", "get_aabb");
}
