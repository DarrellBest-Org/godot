/**************************************************************************/
/*  test_ray_tracing_scene.cpp                                            */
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

TEST_FORCE_LINK(test_ray_tracing_scene)

#include "servers/rendering/renderer_rd/environment/ray_tracing_scene.h"

namespace TestRayTracingScene {

using RendererRD::RayTracingScene;

TEST_CASE("[RayTracingScene] Multimesh items decode to the transform they were set from") {
	const Transform3D transform(Basis(Vector3(1, 2, 3).normalized(), 0.7).scaled(Vector3(1, 2, 3)), Vector3(4, 5, 6));
	// As MeshStorage::_multimesh_instance_set_transform stores it.
	float item[12];
	for (int row = 0; row < 3; row++) {
		item[row * 4 + 0] = transform.basis.rows[row].x;
		item[row * 4 + 1] = transform.basis.rows[row].y;
		item[row * 4 + 2] = transform.basis.rows[row].z;
		item[row * 4 + 3] = transform.origin[row];
	}
	CHECK(RayTracingScene::multimesh_item_transform(item).is_equal_approx(transform));
}

TEST_CASE("[RayTracingScene] Collapsed and broken transforms are not traced") {
	CHECK(RayTracingScene::is_transform_traceable(Transform3D()));
	CHECK_MESSAGE(RayTracingScene::is_transform_traceable(Transform3D(Basis::from_scale(Vector3(-1, 1, 1)), Vector3())), "Mirrored instances are fine.");
	CHECK_FALSE(RayTracingScene::is_transform_traceable(Transform3D(Basis::from_scale(Vector3()), Vector3())));
	CHECK_FALSE(RayTracingScene::is_transform_traceable(Transform3D(Basis::from_scale(Vector3(1, 0, 1)), Vector3())));
	CHECK_FALSE(RayTracingScene::is_transform_traceable(Transform3D(Basis(), Vector3(NAN, 0, 0))));
}

TEST_CASE("[RayTracingScene] Visual layers fold into the instance mask") {
	CHECK(RayTracingScene::layers_to_mask(0) == 0);
	CHECK(RayTracingScene::layers_to_mask(1) == 1);
	CHECK(RayTracingScene::layers_to_mask(1 << 6) == 0x40);
	CHECK_MESSAGE(RayTracingScene::layers_to_mask(1 << 19) == 0x40, "Layers above 7 share the last bit.");
	CHECK_MESSAGE((RayTracingScene::layers_to_mask(UINT32_MAX) & RayTracingScene::MASK_SHADOW_CASTER) == 0, "Layers never set the shadow caster bit.");
}

TEST_CASE("[RayTracingScene] Lightmap captures keep their brightness and direction") {
	const auto direction_byte = [](const RayTracingScene::InstanceRecord &p_record, int p_axis) {
		return int(int8_t((p_record.lightmap >> (8 + p_axis * 8)) & 0xFF));
	};
	Color sh[9];
	sh[0] = Color(1, 1, 1);
	RayTracingScene::InstanceRecord record;
	RayTracingScene::pack_lightmap_capture(sh, record);
	CHECK((record.lightmap & 0xFF) == RayTracingScene::LIGHTMAP_CAPTURE);
	CHECK(Math::half_to_float(record.lightmap_uv_scale[0] & 0xFFFF) == doctest::Approx(0.886f).epsilon(0.01));
	CHECK_MESSAGE((record.lightmap >> 8) == 0, "Uniform light has no direction.");

	// The second band is stored as y, z, x.
	sh[1] = Color(0.5, 0.5, 0.5);
	RayTracingScene::pack_lightmap_capture(sh, record);
	CHECK(direction_byte(record, 0) == 0);
	CHECK(direction_byte(record, 1) > 0);
	CHECK(direction_byte(record, 2) == 0);
	sh[1] = Color();
	sh[3] = Color(-0.5, -0.5, -0.5);
	RayTracingScene::pack_lightmap_capture(sh, record);
	CHECK(direction_byte(record, 0) < 0);
	CHECK(direction_byte(record, 1) == 0);

	for (Color &coefficient : sh) {
		coefficient = Color();
	}
	RayTracingScene::pack_lightmap_capture(sh, record);
	CHECK_MESSAGE((record.lightmap >> 8) == 0, "Darkness packs without dividing by zero.");
}

TEST_CASE("[RayTracingScene] Which materials probe rays pass through") {
	CHECK_FALSE_MESSAGE(RayTracingScene::is_see_through(true, 0.0f), "Opaque and alpha-scissor materials stop the ray whatever their alpha.");
	CHECK_MESSAGE(RayTracingScene::is_see_through(false, 0.3f), "Glass lets it through.");
	CHECK_FALSE_MESSAGE(RayTracingScene::is_see_through(false, 1.0f), "Blended but opaque by colour, as decals on a wall: the same rule as ProbeGIVolume's geometry.");
}

TEST_CASE("[RayTracingScene] Deformed meshes take turns within the budget") {
	using Candidate = RayTracingScene::DeformCandidate;
	const auto candidate = [](uint32_t p_triangles, float p_urgency) {
		Candidate c;
		c.triangles = p_triangles;
		c.urgency = p_urgency;
		return c;
	};
	LocalVector<Candidate> candidates;
	RayTracingScene::limit_deform_candidates(candidates, 100);
	CHECK(candidates.is_empty());

	candidates = LocalVector<Candidate>({ candidate(60, 1), candidate(60, 3), candidate(30, 2), candidate(50, 0.5) });
	RayTracingScene::limit_deform_candidates(candidates, 100);
	REQUIRE_MESSAGE(candidates.size() == 2, "What does not fit waits.");
	CHECK(candidates[0].urgency == 3);
	CHECK(candidates[1].urgency == 2);

	candidates = LocalVector<Candidate>({ candidate(10, 1), candidate(500, 2) });
	RayTracingScene::limit_deform_candidates(candidates, 100);
	REQUIRE_MESSAGE(candidates.size() == 1, "A mesh over the budget is updated alone.");
	CHECK(candidates[0].triangles == 500);
}

TEST_CASE("[RayTracingScene] No deformed mesh waits forever") {
	// One large mesh in view and many small, far ones behind the camera, all moving every frame.
	constexpr uint32_t COUNT = 9;
	const AABB near_bounds(Vector3(-1, -1, -5), Vector3(2, 2, 2));
	const AABB far_bounds(Vector3(0, 0, 500), Vector3(1, 2, 1));
	uint64_t updated_frame[COUNT] = {};
	uint32_t updates[COUNT] = {};
	for (uint64_t frame = 1; frame <= 2000; frame++) {
		LocalVector<RayTracingScene::DeformCandidate> candidates;
		for (uint32_t i = 0; i < COUNT; i++) {
			RayTracingScene::DeformCandidate c;
			c.mesh = RID::from_uint64(i + 1);
			c.triangles = 100;
			c.urgency = RayTracingScene::deform_urgency(i == 0 ? near_bounds : far_bounds, Vector3(), i == 0, frame - updated_frame[i]);
			candidates.push_back(c);
		}
		RayTracingScene::limit_deform_candidates(candidates, 100);
		REQUIRE(candidates.size() == 1);
		const uint32_t updated = candidates[0].mesh.get_id() - 1;
		updated_frame[updated] = frame;
		updates[updated]++;
	}
	for (uint32_t i = 1; i < COUNT; i++) {
		CHECK(updates[i] > 0);
		CHECK_MESSAGE(updates[0] > updates[i] * 10, "The one that shows the most is updated the most.");
	}
	CHECK(RayTracingScene::deform_urgency(far_bounds, Vector3(), false, RayTracingScene::NEVER_UPDATED) > RayTracingScene::deform_urgency(near_bounds, Vector3(), true, 100000));
}

TEST_CASE("[RayTracingScene] Each multimesh item that can be traced is one TLAS instance") {
	const uint32_t stride = 16; // Transform and colour.
	const Transform3D items[4] = {
		Transform3D(Basis(), Vector3(1, 0, 0)),
		Transform3D(Basis::from_scale(Vector3()), Vector3(2, 0, 0)), // Hidden.
		Transform3D(Basis(), Vector3(3, 0, 0)),
		Transform3D(Basis(), Vector3(4, 0, 0)),
	};
	float buffer[4 * stride] = {};
	for (int item = 0; item < 4; item++) {
		for (int row = 0; row < 3; row++) {
			for (int column = 0; column < 3; column++) {
				buffer[item * stride + row * 4 + column] = items[item].basis.rows[row][column];
			}
			buffer[item * stride + row * 4 + 3] = items[item].origin[row];
		}
	}
	const Transform3D transform(Basis(), Vector3(0, 10, 0));
	RD::AccelerationStructureInstance instance;
	instance.id = 7;
	LocalVector<RD::AccelerationStructureInstance> instances;
	CHECK(RayTracingScene::add_tlas_instances(instance, transform, buffer, stride, 3, instances));
	REQUIRE_MESSAGE(instances.size() == 2, "Three are drawn, one of them is scaled to nothing.");
	CHECK(instances[0].transform.origin.is_equal_approx(Vector3(1, 10, 0)));
	CHECK(instances[1].transform.origin.is_equal_approx(Vector3(3, 10, 0)));
	CHECK_MESSAGE(instances[1].id == 7, "All items share the surface's record.");

	CHECK(RayTracingScene::add_tlas_instances(instance, transform, nullptr, 0, 1, instances));
	REQUIRE_MESSAGE(instances.size() == 3, "A single mesh.");
	CHECK(instances[2].transform.is_equal_approx(transform));

	instances.resize(RayTracingScene::MAX_TLAS_INSTANCES - 1);
	CHECK_FALSE(RayTracingScene::add_tlas_instances(instance, transform, buffer, stride, 4, instances));
	CHECK(instances.size() == RayTracingScene::MAX_TLAS_INSTANCES);
}

TEST_CASE("[RayTracingScene] Rays stop to look at masked and see-through instances only") {
	RayTracingScene::InstanceRecord record;
	record.flags = RayTracingScene::INSTANCE_FLAG_TWO_SIDED;
	CHECK_FALSE(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT));
	record.flags = RayTracingScene::INSTANCE_FLAG_ALPHA_MASK | (5 << RayTracingScene::INSTANCE_FLAGS_MASK_LAYER_SHIFT);
	CHECK(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT));
	record.flags = RayTracingScene::INSTANCE_FLAG_NO_SHADOW_MAP;
	CHECK(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT));
	record.flags = RayTracingScene::INSTANCE_FLAG_NO_PROBE_RAYS;
	CHECK(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT));
}

TEST_CASE("[RayTracingScene] Rays that cull by facing follow the material's cull mode") {
	RayTracingScene::InstanceRecord record;
	CHECK_FALSE(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT));
	CHECK_FALSE(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FLIP_FACING_BIT));
	record.flags = RayTracingScene::INSTANCE_FLAG_CULL_FRONT;
	CHECK(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FLIP_FACING_BIT));
	record.flags = RayTracingScene::INSTANCE_FLAG_CULL_FRONT | RayTracingScene::INSTANCE_FLAG_TWO_SIDED;
	CHECK(RayTracingScene::get_tlas_instance_flags(record).has_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT));
}

} // namespace TestRayTracingScene
