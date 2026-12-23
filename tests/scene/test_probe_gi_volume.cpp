/**************************************************************************/
/*  test_probe_gi_volume.cpp                                                 */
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

TEST_FORCE_LINK(test_probe_gi_volume)

#ifndef _3D_DISABLED

#include "scene/3d/light_3d.h"
#include "scene/3d/mesh_instance_3d.h"
#include "scene/3d/multimesh_instance_3d.h"
#include "scene/3d/probe_gi_volume.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"
#include "scene/resources/3d/primitive_meshes.h"
#include "scene/resources/image_texture.h"
#include "scene/resources/material.h"
#include "scene/resources/multimesh.h"

namespace TestProbeGIVolume {

// These run on the dummy renderer: they check the node's own rules (clamps, layout, geometry collection), not the
// GPU passes, which need a real RenderingDevice.

TEST_CASE("[ProbeGIVolume] Probe counts are clamped and fit the atlas") {
	ProbeGIVolume *volume = memnew(ProbeGIVolume);
	CHECK(volume->get_probe_counts() == Vector3i(8, 4, 8));
	CHECK(volume->get_probe_count() == 256);

	volume->set_probe_counts(Vector3i(1, 0, -5));
	CHECK_MESSAGE(volume->get_probe_counts() == Vector3i(2, 2, 2), "Each axis needs at least two probes.");

	volume->set_probe_counts(Vector3i(100, 100, 3));
	CHECK_MESSAGE(volume->get_probe_counts() == Vector3i(64, 64, 3), "Each axis has at most 64 probes.");

	volume->set_probe_counts(Vector3i(64, 4, 64));
	const Vector3i fitted = volume->get_probe_counts();
	CHECK_MESSAGE(fitted.x * fitted.z * 16 <= 16384, "The depth atlas (X times Z tiles of 16 texels) fits a 16384 texture.");
	CHECK(fitted.x == 32);
	CHECK(fitted.z == 32);
	CHECK(fitted.y == 4);

	CHECK_MESSAGE(RenderingServerTypes::ProbeGIVolumeParams::fit_probe_counts(Vector3i(64, 64, 64), 4096) == Vector3i(16, 64, 16),
			"Smaller GPU limits shrink X and Z further.");
	memdelete(volume);
}

TEST_CASE("[SceneTree][ProbeGIVolume] Size and probe positions") {
	ProbeGIVolume *volume = memnew(ProbeGIVolume);
	SceneTree::get_singleton()->get_root()->add_child(volume);
	volume->set_size(Vector3(-1, 0, 4));
	CHECK_MESSAGE(volume->get_size().x > 0.0, "Size stays positive.");
	CHECK(volume->get_size().z == doctest::Approx(4.0));

	volume->set_size(Vector3(10, 4, 10));
	volume->set_probe_counts(Vector3i(3, 2, 3));
	// Probes span the box corner to corner, X fastest, then Y, then Z.
	CHECK(volume->get_probe_position(0).is_equal_approx(Vector3(-5, -2, -5)));
	CHECK(volume->get_probe_position(1).is_equal_approx(Vector3(0, -2, -5)));
	CHECK(volume->get_probe_position(3).is_equal_approx(Vector3(-5, 2, -5)));
	CHECK(volume->get_probe_position(17).is_equal_approx(Vector3(5, 2, 5)));

	ERR_PRINT_OFF;
	CHECK(volume->get_probe_position(18) == Vector3());
	ERR_PRINT_ON;
	memdelete(volume);
}

TEST_CASE("[SceneTree][ProbeGIVolume] Geometry collection") {
	Window *root = SceneTree::get_singleton()->get_root();
	Node3D *scene = memnew(Node3D);
	root->add_child(scene);

	Ref<BoxMesh> box;
	box.instantiate(); // 12 triangles.
	Ref<StandardMaterial3D> shared;
	shared.instantiate();

	ProbeGIVolume *volume = memnew(ProbeGIVolume);
	volume->set_size(Vector3(10, 10, 10));
	scene->add_child(volume);
	CHECK(volume->get_scene_root() == NodePath(".."));

	SUBCASE("Static meshes inside the box are traced, others are not") {
		MeshInstance3D *inside = memnew(MeshInstance3D);
		inside->set_mesh(box);
		inside->set_material_override(shared);
		scene->add_child(inside);

		MeshInstance3D *twin = memnew(MeshInstance3D);
		twin->set_mesh(box);
		twin->set_material_override(shared); // Same material and mesh: read once, counted twice.
		twin->set_position(Vector3(2, 0, 0));
		scene->add_child(twin);

		MeshInstance3D *outside = memnew(MeshInstance3D);
		outside->set_mesh(box);
		outside->set_position(Vector3(100, 0, 0));
		scene->add_child(outside);

		MeshInstance3D *dynamic = memnew(MeshInstance3D);
		dynamic->set_mesh(box);
		dynamic->set_gi_mode(GeometryInstance3D::GI_MODE_DYNAMIC);
		scene->add_child(dynamic);

		MeshInstance3D *glass = memnew(MeshInstance3D);
		glass->set_mesh(box);
		Ref<StandardMaterial3D> glass_material;
		glass_material.instantiate();
		glass_material->set_transparency(BaseMaterial3D::TRANSPARENCY_ALPHA);
		glass_material->set_albedo(Color(1, 1, 1, 0.3));
		glass->set_material_override(glass_material);
		scene->add_child(glass);

		MeshInstance3D *hidden = memnew(MeshInstance3D);
		hidden->set_mesh(box);
		hidden->hide();
		scene->add_child(hidden);

		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_triangle_count() == 24, "Two static boxes inside; far away, dynamic, see-through and hidden ones are left out.");
	}

	SUBCASE("Shader materials are traced, blended ones let light through") {
		// The dummy renderer cannot run shaders: the triangles must survive with their fallback colour.
		Ref<Shader> opaque_shader;
		opaque_shader.instantiate();
		opaque_shader->set_code("shader_type spatial; void fragment() { ALBEDO = COLOR.rgb; }");
		Ref<ShaderMaterial> opaque;
		opaque.instantiate();
		opaque->set_shader(opaque_shader);
		Ref<Shader> blended_shader;
		blended_shader.instantiate();
		blended_shader->set_code("shader_type spatial; void fragment() { ALPHA = 0.3; }");
		Ref<ShaderMaterial> blended;
		blended.instantiate();
		blended->set_shader(blended_shader);

		MeshInstance3D *wall = memnew(MeshInstance3D);
		wall->set_mesh(box);
		wall->set_material_override(opaque);
		scene->add_child(wall);
		MeshInstance3D *twin = memnew(MeshInstance3D);
		twin->set_mesh(box);
		twin->set_material_override(opaque);
		twin->set_position(Vector3(2, 0, 0));
		scene->add_child(twin);
		MeshInstance3D *water = memnew(MeshInstance3D);
		water->set_mesh(box);
		water->set_material_override(blended);
		scene->add_child(water);

		volume->rebuild_geometry();
		CHECK(volume->get_triangle_count() == 24);
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_triangle_count() == 24, "Rebuilding gives the same geometry.");
	}

	SUBCASE("Only shader materials and meshes that changed are rendered again") {
		Ref<Shader> shader;
		shader.instantiate();
		shader->set_code("shader_type spatial; uniform vec3 tint; uniform sampler2D paint; void fragment() { ALBEDO = tint * texture(paint, UV).rgb; }");
		Ref<ShaderMaterial> material;
		material.instantiate();
		material->set_shader(shader);
		Ref<BoxMesh> wall_mesh;
		wall_mesh.instantiate();
		MeshInstance3D *wall = memnew(MeshInstance3D);
		wall->set_mesh(wall_mesh);
		wall->set_material_override(material);
		scene->add_child(wall);
		MeshInstance3D *floor = memnew(MeshInstance3D);
		floor->set_mesh(box);
		floor->set_material_override(material);
		scene->add_child(floor);
		MeshInstance3D *plain = memnew(MeshInstance3D);
		plain->set_mesh(box);
		plain->set_material_override(shared);
		scene->add_child(plain);

		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 2, "Wall and floor; the standard material needs no rendering.");

		wall->set_position(Vector3(1, 0, 0));
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 0, "A wall that only moved keeps its colours.");
		CHECK(volume->get_triangle_count() == 36);

		material->set_shader_parameter("tint", Vector3(1, 0, 0));
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 2, "Both surfaces with the material.");
		material->set_shader_parameter("tint", Vector3(1, 0, 0));
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 0, "The same value changes nothing.");

		const Ref<Image> image = Image::create_empty(4, 4, false, Image::FORMAT_RGBA8);
		const Ref<ImageTexture> texture = ImageTexture::create_from_image(image);
		material->set_shader_parameter("paint", texture);
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 2, "Another texture.");
		texture->update(image);
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 2, "The same texture, painted on.");

		shader->set_code("shader_type spatial; void fragment() { ALBEDO = vec3(0.5); }");
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 2, "Other shader code.");

		wall_mesh->set_size(Vector3(1, 3, 1));
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 1, "Only the mesh that changed.");

		Ref<ShaderMaterial> replacement;
		replacement.instantiate();
		replacement->set_shader(shader);
		wall->set_material_override(replacement);
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 1, "Another material on one of them.");

		wall_mesh.instantiate();
		wall->set_mesh(wall_mesh); // Frees the old mesh.
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 1, "A new mesh in place of a freed one.");

		wall->hide();
		volume->rebuild_geometry();
		CHECK(volume->get_rendered_surface_count() == 0);
		wall->show();
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_rendered_surface_count() == 1, "Colours that a rebuild didn't use are dropped, so they can't pile up.");
	}

	SUBCASE("Meshes near the box are traced too") {
		MeshInstance3D *roof = memnew(MeshInstance3D);
		roof->set_mesh(box);
		roof->set_position(Vector3(0, 8, 0)); // The box ends at 5 m.
		scene->add_child(roof);

		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_triangle_count() == 12, "A roof above the box keeps the sky out.");

		volume->set_geometry_margin(-1.0);
		CHECK(volume->get_geometry_margin() == 0.0);
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_triangle_count() == 0, "Without a margin only the box counts.");
	}

	SUBCASE("MultiMesh instances are traced") {
		Ref<MultiMesh> multimesh;
		multimesh.instantiate();
		multimesh->set_transform_format(MultiMesh::TRANSFORM_3D);
		multimesh->set_mesh(box);
		multimesh->set_instance_count(3);
		multimesh->set_instance_transform(0, Transform3D(Basis(), Vector3(-2, 0, 0)));
		multimesh->set_instance_transform(1, Transform3D(Basis(), Vector3(2, 0, 0)));
		multimesh->set_visible_instance_count(2); // The third is not drawn, so it is not traced.
		MultiMeshInstance3D *instances = memnew(MultiMeshInstance3D);
		instances->set_multimesh(multimesh);
		scene->add_child(instances);

		volume->rebuild_geometry();
		CHECK(volume->get_triangle_count() == 24);
	}

	SUBCASE("Custom geometry replaces the walk over the scene") {
		MeshInstance3D *inside = memnew(MeshInstance3D);
		inside->set_mesh(box);
		scene->add_child(inside);

		const PackedVector3Array triangles = { Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 0, 1), Vector3(0, 90, 0), Vector3(1, 90, 0), Vector3(0, 90, 1) };
		const PackedColorArray albedo = { Color(0.5, 0.5, 0.5), Color(0.2, 0.2, 0.2) };
		volume->set_custom_geometry(triangles, albedo);
		CHECK(volume->has_custom_geometry());
		CHECK_MESSAGE(volume->get_triangle_count() == 2, "Only the given triangles, not clipped to the box.");
		volume->set_position(Vector3(5, 0, 0));
		volume->rebuild_geometry();
		CHECK_MESSAGE(volume->get_triangle_count() == 2, "Kept when the volume moves.");

		ERR_PRINT_OFF;
		volume->set_custom_geometry(triangles, PackedColorArray());
		volume->set_custom_geometry(triangles, albedo, PackedColorArray(), PackedByteArray({ 1 }));
		ERR_PRINT_ON;
		CHECK_MESSAGE(volume->get_triangle_count() == 2, "Mismatched arrays are refused.");

		volume->set_position(Vector3());
		volume->clear_custom_geometry();
		volume->rebuild_geometry();
		CHECK_FALSE(volume->has_custom_geometry());
		CHECK(volume->get_triangle_count() == 12);
	}

	SUBCASE("Custom lights replace the search of the scene") {
		OmniLight3D *found = memnew(OmniLight3D);
		scene->add_child(found);
		OmniLight3D *lamp = memnew(OmniLight3D);
		root->add_child(lamp); // Not under scene_root.
		OmniLight3D *far_lamp = memnew(OmniLight3D);
		far_lamp->set_position(Vector3(500, 0, 0));
		root->add_child(far_lamp);

		volume->refresh_lights();
		CHECK(volume->get_light_count() == 1);

		TypedArray<Light3D> given;
		given.push_back(lamp);
		given.push_back(far_lamp);
		volume->set_custom_lights(given);
		CHECK(volume->has_custom_lights());
		CHECK_MESSAGE(volume->get_light_count() == 1, "A lamp out of reach is left out.");
		lamp->hide();
		volume->refresh_lights();
		CHECK(volume->get_light_count() == 0);
		lamp->show();
		volume->refresh_lights();
		CHECK_MESSAGE(volume->get_light_count() == 1, "The list is kept while a light is off.");

		memdelete(lamp);
		memdelete(far_lamp);
		volume->refresh_lights();
		CHECK_MESSAGE(volume->get_light_count() == 0, "Freed lights are ignored.");
		volume->clear_custom_lights();
		CHECK(volume->get_light_count() == 1);
	}

	SUBCASE("Leaving and re-entering the tree") {
		scene->remove_child(volume);
		CHECK(volume->get_triangle_count() == 0);
		volume->rebuild_geometry(); // Out of the tree: does nothing.
		CHECK(volume->get_triangle_count() == 0);
		scene->add_child(volume);
		volume->rebuild_geometry();
		CHECK(volume->get_triangle_count() == 0);
		CHECK(volume->get_irradiance_image().is_null()); // The dummy renderer has no probes to read back.
	}

	memdelete(scene);
}

} // namespace TestProbeGIVolume

#endif // _3D_DISABLED
