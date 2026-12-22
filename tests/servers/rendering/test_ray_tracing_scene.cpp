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

} // namespace TestRayTracingScene
