/**************************************************************************/
/*  trimmed_mesh.cpp                                                      */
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

#include "trimmed_mesh.h"

#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "servers/rendering/rendering_server.h"

void TrimmedMesh::_build() const {
	if (built) {
		return;
	}
	built = true;
	RenderingServer *rs = RenderingServer::get_singleton();
	rs->mesh_clear(mesh);
	if (source.is_null()) {
		return;
	}
	const RID source_rid = source->get_rid();
	bool whole = true;
	for (int i = 0; i < source->get_surface_count(); i++) {
		PackedByteArray hidden;
		if (i < hidden_vertices.size()) {
			hidden = hidden_vertices[i];
		}
		if (!hidden.is_empty() && hidden.size() != source->surface_get_array_len(i)) {
			ERR_PRINT(vformat("Surface %d has %d vertices, but %d are listed in hidden_vertices. All of it is shown.", i, source->surface_get_array_len(i), hidden.size()));
			hidden.clear();
		}
		whole = whole && hidden.is_empty();
		rs->mesh_add_trimmed_surface(mesh, source_rid, i, hidden);
		if (i < materials.size() && materials[i].is_valid()) {
			rs->mesh_surface_set_material(mesh, i, materials[i]->get_rid());
		}
	}
	// The source's shadow mesh has all of its triangles.
	const Ref<ArrayMesh> array_source = source;
	const Ref<ArrayMesh> shadow_mesh = whole && array_source.is_valid() ? array_source->get_shadow_mesh() : Ref<ArrayMesh>();
	rs->mesh_set_shadow_mesh(mesh, shadow_mesh.is_valid() ? shadow_mesh->get_rid() : RID());
}

void TrimmedMesh::_update() {
	clear_cache();
	if (built) {
		// Whoever asked for it keeps the RID, and does not ask again.
		built = false;
		_build();
	}
	emit_changed();
}

void TrimmedMesh::_source_changed() {
	_update();
}

void TrimmedMesh::set_source(const Ref<Mesh> &p_source) {
	if (source == p_source) {
		return;
	}
	for (Ref<TrimmedMesh> other = p_source; other.is_valid(); other = other->source) {
		ERR_FAIL_COND_MSG(other == this, "A TrimmedMesh can't be its own source.");
	}
	if (source.is_valid()) {
		source->disconnect_changed(callable_mp(this, &TrimmedMesh::_source_changed));
	}
	source = p_source;
	if (source.is_valid()) {
		source->get_rid(); // A PrimitiveMesh is made, and reports it as a change, when first asked for.
		source->connect_changed(callable_mp(this, &TrimmedMesh::_source_changed));
	}
	_update();
}

Ref<Mesh> TrimmedMesh::get_source() const {
	return source;
}

void TrimmedMesh::set_hidden_vertices(const TypedArray<PackedByteArray> &p_hidden_vertices) {
	hidden_vertices = p_hidden_vertices.duplicate();
	_update();
}

TypedArray<PackedByteArray> TrimmedMesh::get_hidden_vertices() const {
	return hidden_vertices.duplicate();
}

int TrimmedMesh::surface_get_array_index_len(int p_idx) const {
	ERR_FAIL_INDEX_V(p_idx, get_surface_count(), 0);
	const Array arrays = surface_get_arrays(p_idx);
	return PackedInt32Array(arrays[ARRAY_INDEX]).size();
}

Array TrimmedMesh::surface_get_arrays(int p_surface) const {
	ERR_FAIL_INDEX_V(p_surface, get_surface_count(), Array());
	_build();
	return RenderingServer::get_singleton()->mesh_surface_get_arrays(mesh, p_surface);
}

Dictionary TrimmedMesh::surface_get_lods(int p_surface) const {
	ERR_FAIL_INDEX_V(p_surface, get_surface_count(), Dictionary());
	_build();
	return RenderingServer::get_singleton()->mesh_surface_get_lods(mesh, p_surface);
}

BitField<Mesh::ArrayFormat> TrimmedMesh::surface_get_format(int p_idx) const {
	ERR_FAIL_INDEX_V(p_idx, get_surface_count(), 0);
	BitField<ArrayFormat> format = source->surface_get_format(p_idx);
	if (p_idx < hidden_vertices.size() && surface_get_primitive_type(p_idx) == PRIMITIVE_TRIANGLES) {
		// A mismatched mask is ignored by _build(), so the original index format still applies.
		const PackedByteArray hidden = hidden_vertices[p_idx];
		if (!hidden.is_empty() && hidden.size() == source->surface_get_array_len(p_idx)) {
			format.set_flag(ARRAY_FORMAT_INDEX);
		}
	}
	return format;
}

void TrimmedMesh::surface_set_material(int p_idx, const Ref<Material> &p_material) {
	ERR_FAIL_INDEX(p_idx, get_surface_count());
	if (p_idx >= materials.size()) {
		if (p_material.is_null()) {
			return;
		}
		materials.resize(p_idx + 1);
	}
	if (materials[p_idx] == p_material) {
		return;
	}
	materials.write[p_idx] = p_material;
	if (built) {
		const Ref<Material> shown = surface_get_material(p_idx);
		RenderingServer::get_singleton()->mesh_surface_set_material(mesh, p_idx, shown.is_valid() ? shown->get_rid() : RID());
	}
	emit_changed();
}

void TrimmedMesh::set_blend_shape_name(int p_index, const StringName &p_name) {
	ERR_FAIL_MSG("The blend shapes of a TrimmedMesh are those of its source. Rename them there.");
}

RID TrimmedMesh::get_rid() const {
	_build();
	return mesh;
}

int TrimmedMesh::get_surface_count() const {
	return source.is_valid() ? source->get_surface_count() : 0;
}

int TrimmedMesh::surface_get_array_len(int p_idx) const {
	return source.is_valid() ? source->surface_get_array_len(p_idx) : 0;
}

TypedArray<Array> TrimmedMesh::surface_get_blend_shape_arrays(int p_surface) const {
	return source.is_valid() ? source->surface_get_blend_shape_arrays(p_surface) : TypedArray<Array>();
}

Mesh::PrimitiveType TrimmedMesh::surface_get_primitive_type(int p_idx) const {
	return source.is_valid() ? source->surface_get_primitive_type(p_idx) : PRIMITIVE_TRIANGLES;
}

Ref<Material> TrimmedMesh::surface_get_material(int p_idx) const {
	if (p_idx >= 0 && p_idx < materials.size() && materials[p_idx].is_valid()) {
		return materials[p_idx];
	}
	return source.is_valid() ? source->surface_get_material(p_idx) : Ref<Material>();
}

int TrimmedMesh::get_blend_shape_count() const {
	return source.is_valid() ? source->get_blend_shape_count() : 0;
}

StringName TrimmedMesh::get_blend_shape_name(int p_index) const {
	return source.is_valid() ? source->get_blend_shape_name(p_index) : StringName();
}

AABB TrimmedMesh::get_aabb() const {
	return source.is_valid() ? source->get_aabb() : AABB();
}

int TrimmedMesh::get_builtin_bind_pose_count() const {
	return source.is_valid() ? source->get_builtin_bind_pose_count() : 0;
}

Transform3D TrimmedMesh::get_builtin_bind_pose(int p_index) const {
	return source.is_valid() ? source->get_builtin_bind_pose(p_index) : Transform3D();
}

// The surface that "surface_N/material" is about, or -1.
int TrimmedMesh::_get_material_surface(const StringName &p_property) {
	const String property = p_property;
	if (!property.begins_with("surface_") || !property.ends_with("/material")) {
		return -1;
	}
	const String number = property.trim_prefix("surface_").trim_suffix("/material");
	return number.is_valid_int() ? number.to_int() : -1;
}

bool TrimmedMesh::_set(const StringName &p_name, const Variant &p_value) {
	const int surface = _get_material_surface(p_name);
	if (surface < 0 || surface >= RSE::MAX_MESH_SURFACES) {
		return false;
	}
	if (surface < get_surface_count()) {
		surface_set_material(surface, p_value);
	} else { // The source may come after it.
		if (surface >= materials.size()) {
			materials.resize(surface + 1);
		}
		materials.write[surface] = p_value;
	}
	return true;
}

bool TrimmedMesh::_get(const StringName &p_name, Variant &r_ret) const {
	const int surface = _get_material_surface(p_name);
	if (surface < 0 || surface >= MAX(get_surface_count(), materials.size())) {
		return false;
	}
	r_ret = surface < materials.size() ? materials[surface] : Ref<Material>();
	return true;
}

void TrimmedMesh::_get_property_list(List<PropertyInfo> *p_list) const {
	for (int i = 0; i < MAX(get_surface_count(), materials.size()); i++) {
		p_list->push_back(PropertyInfo(Variant::OBJECT, vformat("surface_%d/material", i), PROPERTY_HINT_RESOURCE_TYPE, "BaseMaterial3D,ShaderMaterial"));
	}
}

void TrimmedMesh::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_source", "source"), &TrimmedMesh::set_source);
	ClassDB::bind_method(D_METHOD("get_source"), &TrimmedMesh::get_source);
	ClassDB::bind_method(D_METHOD("set_hidden_vertices", "hidden_vertices"), &TrimmedMesh::set_hidden_vertices);
	ClassDB::bind_method(D_METHOD("get_hidden_vertices"), &TrimmedMesh::get_hidden_vertices);

	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "source", PROPERTY_HINT_RESOURCE_TYPE, Mesh::get_class_static()), "set_source", "get_source");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "hidden_vertices", PROPERTY_HINT_ARRAY_TYPE, "PackedByteArray", PROPERTY_USAGE_NO_EDITOR), "set_hidden_vertices", "get_hidden_vertices");
}

TrimmedMesh::TrimmedMesh() {
	mesh = RenderingServer::get_singleton()->mesh_create();
}

TrimmedMesh::~TrimmedMesh() {
	ERR_FAIL_NULL(RenderingServer::get_singleton());
	RenderingServer::get_singleton()->free_rid(mesh);
}
