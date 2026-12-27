/**************************************************************************/
/*  test_trimmed_mesh.cpp                                                 */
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

TEST_FORCE_LINK(test_trimmed_mesh)

#include "scene/resources/material.h"
#include "scene/resources/trimmed_mesh.h"
#include "servers/rendering/rendering_server.h"
#include "tests/signal_watcher.h"

namespace TestTrimmedMesh {

// Two triangles that share an edge: 0 1 2 and 2 1 3, and one level of detail with the first of them.
static Ref<ArrayMesh> make_source(bool p_indexed = true, Mesh::PrimitiveType p_primitive = Mesh::PRIMITIVE_TRIANGLES) {
	Array arrays;
	arrays.resize(Mesh::ARRAY_MAX);
	Array shape;
	shape.resize(Mesh::ARRAY_MAX);
	Dictionary lods;
	if (p_indexed) {
		arrays[Mesh::ARRAY_VERTEX] = PackedVector3Array({ Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(1, 1, 0) });
		arrays[Mesh::ARRAY_INDEX] = PackedInt32Array({ 0, 1, 2, 2, 1, 3 });
		shape[Mesh::ARRAY_VERTEX] = PackedVector3Array({ Vector3(0, 0, 1), Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(1, 1, 0) });
		lods[0.5] = PackedInt32Array({ 0, 1, 2 });
	} else {
		arrays[Mesh::ARRAY_VERTEX] = PackedVector3Array({ Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 1, 0), Vector3(1, 0, 0), Vector3(1, 1, 0) });
		shape[Mesh::ARRAY_VERTEX] = arrays[Mesh::ARRAY_VERTEX];
	}
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	mesh->add_blend_shape("Raised");
	TypedArray<Array> shapes;
	shapes.push_back(shape);
	mesh->add_surface_from_arrays(p_primitive, arrays, shapes, lods);
	return mesh;
}

static PackedInt32Array indices_of(const Ref<Mesh> &p_mesh, int p_surface = 0) {
	return p_mesh->surface_get_arrays(p_surface)[Mesh::ARRAY_INDEX];
}

static TypedArray<PackedByteArray> hide(const PackedByteArray &p_vertices) {
	TypedArray<PackedByteArray> hidden;
	hidden.push_back(p_vertices);
	return hidden;
}

TEST_CASE("[SceneTree][TrimmedMesh] Without a source it is empty") {
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	CHECK(trimmed->get_rid().is_valid());
	CHECK(trimmed->get_surface_count() == 0);
	CHECK(trimmed->get_blend_shape_count() == 0);
}

TEST_CASE("[SceneTree][TrimmedMesh] Leaves out triangles whose corners are all hidden") {
	const Ref<ArrayMesh> source = make_source();
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	trimmed->set_source(source);

	SUBCASE("Nothing hidden") {
		CHECK(indices_of(trimmed) == PackedInt32Array({ 0, 1, 2, 2, 1, 3 }));
	}
	SUBCASE("One triangle hidden, in the levels of detail too") {
		trimmed->set_hidden_vertices(hide({ 1, 1, 1, 0 }));
		CHECK(indices_of(trimmed) == PackedInt32Array({ 2, 1, 3 }));
		CHECK(trimmed->surface_get_array_index_len(0) == 3);
		const Dictionary lods = trimmed->surface_get_lods(0);
		REQUIRE(lods.size() == 1);
		CHECK_MESSAGE(PackedInt32Array(lods.values()[0]) == PackedInt32Array({ 0, 0, 0 }), "Nothing is left of it but an empty triangle.");
	}
	SUBCASE("A triangle with one corner in sight stays") {
		trimmed->set_hidden_vertices(hide({ 0, 1, 1, 0 }));
		CHECK(indices_of(trimmed) == PackedInt32Array({ 0, 1, 2, 2, 1, 3 }));
	}
	SUBCASE("All hidden") {
		trimmed->set_hidden_vertices(hide({ 1, 1, 1, 1 }));
		CHECK_MESSAGE(indices_of(trimmed) == PackedInt32Array({ 0, 0, 0 }), "The surface stays, so that materials keep their places.");
		CHECK(trimmed->get_surface_count() == 1);
	}
	SUBCASE("The source keeps its triangles") {
		trimmed->set_hidden_vertices(hide({ 1, 1, 1, 0 }));
		trimmed->get_rid();
		CHECK(indices_of(source) == PackedInt32Array({ 0, 1, 2, 2, 1, 3 }));
	}
	SUBCASE("A trimmed mesh can be trimmed further") {
		trimmed->set_hidden_vertices(hide({ 1, 1, 1, 0 }));
		Ref<TrimmedMesh> further;
		further.instantiate();
		further->set_source(trimmed);
		CHECK(indices_of(further) == PackedInt32Array({ 2, 1, 3 }));
	}
	SUBCASE("The wrong number of vertices hides nothing") {
		trimmed->set_hidden_vertices(hide({ 1, 1, 1 }));
		ERR_PRINT_OFF;
		CHECK(indices_of(trimmed) == PackedInt32Array({ 0, 1, 2, 2, 1, 3 }));
		ERR_PRINT_ON;
	}
}

TEST_CASE("[SceneTree][TrimmedMesh] Surfaces without indices, and those not made of triangles") {
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	trimmed->set_source(make_source(false));
	// A mask with the wrong vertex count is ignored, including in the reported format.
	trimmed->set_hidden_vertices(hide({ 1, 1, 1 }));
	ERR_PRINT_OFF;
	CHECK(indices_of(trimmed).is_empty());
	ERR_PRINT_ON;
	CHECK_FALSE(trimmed->surface_get_format(0).has_flag(Mesh::ARRAY_FORMAT_INDEX));

	trimmed->set_hidden_vertices(hide({ 1, 1, 1, 0, 0, 0 }));
	CHECK(indices_of(trimmed) == PackedInt32Array({ 3, 4, 5 }));
	CHECK(trimmed->surface_get_format(0).has_flag(Mesh::ARRAY_FORMAT_INDEX));

	trimmed->set_source(make_source(false, Mesh::PRIMITIVE_POINTS));
	CHECK(indices_of(trimmed).is_empty());
	CHECK_FALSE(trimmed->surface_get_format(0).has_flag(Mesh::ARRAY_FORMAT_INDEX));
}

TEST_CASE("[SceneTree][TrimmedMesh] Everything else is that of the source") {
	const Ref<ArrayMesh> source = make_source();
	Ref<StandardMaterial3D> material;
	material.instantiate();
	source->surface_set_material(0, material);
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	trimmed->set_source(source);
	trimmed->set_hidden_vertices(hide({ 1, 1, 1, 0 }));

	CHECK(trimmed->get_blend_shape_count() == 1);
	CHECK(trimmed->get_blend_shape_name(0) == StringName("Raised"));
	CHECK(trimmed->surface_get_array_len(0) == 4);
	CHECK(trimmed->surface_get_blend_shape_arrays(0) == source->surface_get_blend_shape_arrays(0));
	CHECK(trimmed->surface_get_material(0) == material);
	CHECK(RenderingServer::get_singleton()->mesh_surface_get_material(trimmed->get_rid(), 0) == material->get_rid());
	CHECK(trimmed->get_aabb() == source->get_aabb());
}

TEST_CASE("[SceneTree][TrimmedMesh] Can have materials of its own") {
	RenderingServer *rs = RenderingServer::get_singleton();
	const Ref<ArrayMesh> source = make_source();
	Ref<StandardMaterial3D> first;
	first.instantiate();
	Ref<StandardMaterial3D> second;
	second.instantiate();
	Ref<StandardMaterial3D> own;
	own.instantiate();
	source->surface_set_material(0, first);
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	trimmed->set_source(source);
	const RID rid = trimmed->get_rid();

	trimmed->surface_set_material(0, own);
	CHECK(trimmed->surface_get_material(0) == own);
	CHECK(rs->mesh_surface_get_material(rid, 0) == own->get_rid());
	CHECK_MESSAGE(source->surface_get_material(0) == first, "The material that others use as well is not replaced.");

	source->surface_set_material(0, second);
	CHECK_MESSAGE(rs->mesh_surface_get_material(rid, 0) == own->get_rid(), "It stays when the source changes.");

	const Ref<TrimmedMesh> copy = trimmed->duplicate();
	CHECK(copy->surface_get_material(0) == own);

	trimmed->surface_set_material(0, Ref<Material>());
	CHECK(trimmed->surface_get_material(0) == second);
	CHECK(rs->mesh_surface_get_material(rid, 0) == second->get_rid());

	// A file may name the material before the source.
	Ref<TrimmedMesh> loaded;
	loaded.instantiate();
	loaded->set("surface_0/material", own);
	loaded->set_source(source);
	CHECK(rs->mesh_surface_get_material(loaded->get_rid(), 0) == own->get_rid());

	ERR_PRINT_OFF;
	trimmed->surface_set_material(1, own);
	ERR_PRINT_ON;
	CHECK(trimmed->surface_get_material(0) == second);
}

TEST_CASE("[SceneTree][TrimmedMesh] Follows changes") {
	const Ref<ArrayMesh> source = make_source();
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	trimmed->set_source(source);
	const RID rid = trimmed->get_rid();
	SIGNAL_WATCH(trimmed.ptr(), "changed");
	const Array empty_signal_args = { {} };

	trimmed->set_hidden_vertices(hide({ 1, 1, 1, 0 }));
	SIGNAL_CHECK("changed", empty_signal_args);
	CHECK(trimmed->get_rid() == rid);
	CHECK(indices_of(trimmed) == PackedInt32Array({ 2, 1, 3 }));

	source->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, source->surface_get_arrays(0), source->surface_get_blend_shape_arrays(0));
	SIGNAL_CHECK("changed", empty_signal_args);
	CHECK(trimmed->get_surface_count() == 2);
	CHECK(RenderingServer::get_singleton()->mesh_get_surface_count(rid) == 2);
	CHECK(indices_of(trimmed, 1) == PackedInt32Array({ 0, 1, 2, 2, 1, 3 }));

	// What is handed out is a copy.
	TypedArray<PackedByteArray> hidden = trimmed->get_hidden_vertices();
	hidden.clear();
	CHECK(trimmed->get_hidden_vertices().size() == 1);
	SIGNAL_UNWATCH(trimmed.ptr(), "changed");
}

TEST_CASE("[SceneTree][TrimmedMesh] An existing RID tracks source mode and surface removal") {
	const Ref<ArrayMesh> source = make_source();
	Ref<TrimmedMesh> trimmed;
	trimmed.instantiate();
	trimmed->set_source(source);
	const RID rid = trimmed->get_rid();
	RenderingServer *rs = RenderingServer::get_singleton();
	REQUIRE(rs->mesh_get_surface_count(rid) == 1);
	REQUIRE(rs->mesh_get_blend_shape_mode(rid) == RSE::BLEND_SHAPE_MODE_RELATIVE);

	source->set_blend_shape_mode(Mesh::BLEND_SHAPE_MODE_NORMALIZED);
	CHECK(rs->mesh_get_blend_shape_mode(rid) == RSE::BLEND_SHAPE_MODE_NORMALIZED);
	source->clear_surfaces();
	CHECK(trimmed->get_surface_count() == 0);
	CHECK(rs->mesh_get_surface_count(rid) == 0);
}

TEST_CASE("[SceneTree][TrimmedMesh] Can't be its own source") {
	Ref<TrimmedMesh> a;
	a.instantiate();
	Ref<TrimmedMesh> b;
	b.instantiate();
	b->set_source(a);
	ERR_PRINT_OFF;
	a->set_source(a);
	CHECK(a->get_source().is_null());
	a->set_source(b);
	CHECK(a->get_source().is_null());
	ERR_PRINT_ON;
}

} // namespace TestTrimmedMesh
