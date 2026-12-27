/**************************************************************************/
/*  test_pose_driver_3d.cpp                                               */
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

TEST_FORCE_LINK(test_pose_driver_3d)

#ifndef _3D_DISABLED

#include "scene/3d/copy_transform_modifier_3d.h"
#include "scene/3d/mesh_instance_3d.h"
#include "scene/3d/pose_driver_3d.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"
#include "scene/resources/3d/primitive_meshes.h"

namespace TestPoseDriver3D {

static Ref<ArrayMesh> make_mesh(const Vector<StringName> &p_shapes) {
	Ref<BoxMesh> box;
	box.instantiate();
	const Array arrays = box->get_mesh_arrays();
	Array shape;
	shape.resize(Mesh::ARRAY_MAX);
	shape[Mesh::ARRAY_VERTEX] = arrays[Mesh::ARRAY_VERTEX];
	shape[Mesh::ARRAY_NORMAL] = arrays[Mesh::ARRAY_NORMAL];
	shape[Mesh::ARRAY_TANGENT] = arrays[Mesh::ARRAY_TANGENT];
	TypedArray<Array> shapes;
	Ref<ArrayMesh> mesh;
	mesh.instantiate();
	for (const StringName &name : p_shapes) {
		mesh->add_blend_shape(name);
		shapes.push_back(shape);
	}
	mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays, shapes);
	return mesh;
}

// An upper arm along +Y with a rest that is not the identity, a mesh and a driver.
struct Rig {
	Skeleton3D *skeleton = memnew(Skeleton3D);
	MeshInstance3D *mesh = memnew(MeshInstance3D);
	PoseDriver3D *driver = memnew(PoseDriver3D);
	Quaternion rest = Quaternion(Vector3(1, 0, 0), 0.4);
	int arm = -1;

	Rig(const Ref<Mesh> &p_mesh) {
		SceneTree::get_singleton()->get_root()->add_child(skeleton);
		skeleton->add_bone("root");
		arm = skeleton->add_bone("arm");
		skeleton->set_bone_parent(arm, 0);
		skeleton->set_bone_rest(arm, Transform3D(Basis(rest), Vector3(0, 1, 0)));
		skeleton->reset_bone_poses();
		mesh->set_mesh(p_mesh);
		skeleton->add_child(mesh);
		skeleton->add_child(driver);
		driver->set_bone_name("arm");
	}

	~Rig() {
		memdelete(skeleton);
	}

	Quaternion turned(const Vector3 &p_axis, double p_degrees) const {
		return Quaternion(p_axis, Math::deg_to_rad(p_degrees)) * rest;
	}

	void update() {
		skeleton->notification(Skeleton3D::NOTIFICATION_UPDATE_SKELETON);
	}

	void pose(const Quaternion &p_rotation) {
		skeleton->set_bone_pose_rotation(arm, p_rotation);
		update();
	}

	float shape(const StringName &p_name) const {
		return mesh->get_blend_shape_value(mesh->find_blend_shape_by_name(p_name));
	}
};

static bool near(double p_a, double p_b) {
	return Math::abs(p_a - p_b) < 0.001;
}

TEST_CASE("[SceneTree][PoseDriver3D] Each example is met exactly, in both modes") {
	for (int mode = 0; mode < 2; mode++) {
		Rig rig(make_mesh({ "up", "front", "side" }));
		rig.driver->set_match_mode((PoseDriver3D::MatchMode)mode);
		const Quaternion rotations[3] = { rig.turned(Vector3(0, 0, 1), 90), rig.turned(Vector3(1, 0, 0), 70), rig.turned(Vector3(0, 0, 1), -50) };
		const StringName names[3] = { "up", "front", "side" };
		for (int i = 0; i < 3; i++) {
			rig.driver->add_pose(rotations[i], names[i]);
		}
		for (int i = 0; i < 3; i++) {
			rig.pose(rotations[i]);
			for (int j = 0; j < 3; j++) {
				CHECK(near(rig.shape(names[j]), i == j ? 1.0 : 0.0));
				CHECK(near(rig.driver->get_pose_weight(j), i == j ? 1.0 : 0.0));
			}
			rig.pose(-rotations[i]); // The same rotation.
			CHECK(near(rig.shape(names[i]), 1.0));
		}
		rig.pose(rig.rest);
		for (int j = 0; j < 3; j++) {
			CHECK(near(rig.shape(names[j]), 0.0));
		}
	}
}

TEST_CASE("[SceneTree][PoseDriver3D] Weights rise steadily, without jumps, and stay in range") {
	Rig rig(make_mesh({ "up", "front" }));
	rig.driver->add_pose(rig.turned(Vector3(0, 0, 1), 90), "up");
	rig.driver->add_pose(rig.turned(Vector3(1, 0, 0), 70), "front");
	double last = 0.0;
	bool rising = true;
	double largest_step = 0.0;
	for (int degrees = 0; degrees <= 90; degrees++) {
		rig.pose(rig.turned(Vector3(0, 0, 1), degrees));
		const double weight = rig.shape("up");
		rising = rising && weight >= last - 0.0001;
		largest_step = MAX(largest_step, weight - last);
		last = weight;
	}
	CHECK(rising);
	CHECK(largest_step < 0.03);
	CHECK(near(last, 1.0));

	bool in_range = true;
	double last_up = -1.0;
	double largest_change = 0.0;
	for (int degrees = 0; degrees <= 360; degrees++) {
		rig.pose(rig.turned(Vector3(0.3, 0.5, 0.81).normalized(), degrees));
		const double up = rig.shape("up");
		const double front = rig.shape("front");
		in_range = in_range && up >= 0.0 && up <= 1.0 && front >= 0.0 && front <= 1.0;
		if (last_up >= 0.0) {
			largest_change = MAX(largest_change, Math::abs(up - last_up));
		}
		last_up = up;
	}
	CHECK(in_range);
	CHECK(largest_change < 0.03);
}

TEST_CASE("[SceneTree][PoseDriver3D] The correction does not fade between examples or past the last one") {
	Rig rig(make_mesh({ "a", "b", "c" }));
	rig.driver->add_pose(rig.turned(Vector3(0, 0, 1), 30), "a");
	rig.driver->add_pose(rig.turned(Vector3(0, 0, 1), 60), "b");
	rig.driver->add_pose(rig.turned(Vector3(0, 0, 1), 110), "c");
	double lowest = 1.0;
	double highest = 0.0;
	for (int degrees = 30; degrees <= 110; degrees++) {
		rig.pose(rig.turned(Vector3(0, 0, 1), degrees));
		const double total = rig.shape("a") + rig.shape("b") + rig.shape("c");
		lowest = MIN(lowest, total);
		highest = MAX(highest, total);
	}
	CHECK(lowest > 0.95);
	CHECK(highest < 1.001);
	rig.pose(rig.turned(Vector3(0, 0, 1), 140));
	CHECK(rig.shape("c") > 0.95);
	rig.pose(rig.turned(Vector3(0, 0, 1), -40)); // Past rest, the other way.
	CHECK(rig.shape("a") + rig.shape("b") + rig.shape("c") < 0.05);

	rig.driver->set_falloff(Math::deg_to_rad(2.0)); // So narrow that every kernel is almost 0 between examples.
	rig.pose(rig.turned(Vector3(0, 0, 1), 140));
	CHECK(near(rig.shape("c"), 1.0));
}

TEST_CASE("[SceneTree][PoseDriver3D] Direction ignores twist, Rotation does not") {
	Rig rig(make_mesh({ "up" }));
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	const Quaternion twisted = up * Quaternion(Vector3(0, 1, 0), Math::deg_to_rad(80.0));
	rig.driver->add_pose(up, "up");
	rig.pose(twisted);
	CHECK(near(rig.shape("up"), 1.0));
	rig.driver->set_match_mode(PoseDriver3D::MATCH_MODE_ROTATION);
	rig.driver->add_pose(twisted, StringName()); // Holds the correction off when twisted.
	rig.pose(twisted);
	CHECK(near(rig.shape("up"), 0.0));
	rig.pose(up);
	CHECK(near(rig.shape("up"), 1.0));
}

TEST_CASE("[SceneTree][PoseDriver3D] It sees what an earlier modifier did, and the parent's turn is left out") {
	Rig rig(make_mesh({ "up" }));
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	rig.driver->add_pose(up, "up");

	const int source = rig.skeleton->add_bone("source");
	rig.skeleton->set_bone_parent(source, 0);
	rig.skeleton->set_bone_pose_rotation(source, up);
	CopyTransformModifier3D *copy = memnew(CopyTransformModifier3D);
	copy->set_setting_count(1);
	copy->set_reference_bone(0, source);
	copy->set_apply_bone(0, rig.arm);
	copy->set_relative(0, false);
	rig.skeleton->add_child(copy);
	rig.skeleton->move_child(copy, 0);
	rig.pose(rig.rest);
	CHECK(near(rig.shape("up"), 1.0));

	copy->set_active(false);
	rig.skeleton->set_bone_pose_rotation(0, Quaternion(Vector3(0, 0, 1), 1.2));
	rig.pose(rig.rest);
	CHECK(near(rig.shape("up"), 0.0));
}

TEST_CASE("[SceneTree][PoseDriver3D] Two characters can share one mesh") {
	const Ref<ArrayMesh> mesh = make_mesh({ "up" });
	Rig a(mesh);
	Rig b(mesh);
	const Quaternion up = a.turned(Vector3(0, 0, 1), 90);
	a.driver->add_pose(up, "up");
	b.driver->add_pose(up, "up");
	a.pose(up);
	b.pose(b.rest);
	CHECK(near(a.shape("up"), 1.0));
	CHECK(near(b.shape("up"), 0.0));
}

TEST_CASE("[SceneTree][PoseDriver3D] Influence scales, poses can share a shape, and nothing stays behind") {
	Rig rig(make_mesh({ "up", "own" }));
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	const Quaternion down = rig.turned(Vector3(0, 0, 1), -90);
	rig.driver->add_pose(up, "up");
	rig.driver->add_pose(down, "up");
	rig.mesh->set_blend_shape_value(rig.mesh->find_blend_shape_by_name("own"), 0.3);
	rig.pose(up);
	CHECK(near(rig.shape("up"), 1.0));
	rig.pose(down);
	CHECK(near(rig.shape("up"), 1.0));
	CHECK(near(rig.shape("own"), 0.3));

	rig.driver->set_influence(0.5);
	rig.pose(up);
	CHECK(near(rig.shape("up"), 0.5));
	rig.driver->set_influence(1.0);
	rig.pose(up);

	rig.driver->set_active(false);
	CHECK(near(rig.shape("up"), 0.0));
	rig.driver->set_active(true);
	rig.update();
	CHECK(near(rig.shape("up"), 1.0));
	rig.driver->set_pose_blend_shape(0, StringName());
	rig.driver->set_pose_blend_shape(1, StringName());
	rig.update();
	CHECK(near(rig.shape("up"), 0.0));
	rig.driver->set_pose_blend_shape(0, "up");
	rig.update();
	CHECK(near(rig.shape("up"), 1.0));
	rig.skeleton->remove_child(rig.driver);
	CHECK(near(rig.shape("up"), 0.0));
	rig.skeleton->add_child(rig.driver);
	CHECK(near(rig.shape("own"), 0.3));
}

TEST_CASE("[SceneTree][PoseDriver3D] Meshes that come, go and change are followed") {
	Rig rig(make_mesh({ "up" }));
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	rig.driver->add_pose(up, "up");
	rig.pose(up);

	rig.mesh->set_mesh(make_mesh({ "other", "up" }));
	rig.pose(up);
	CHECK(near(rig.shape("up"), 1.0));
	CHECK(near(rig.shape("other"), 0.0));

	rig.mesh->set_mesh(make_mesh({ "up", "other" }));
	rig.driver->set_active(false); // Before any update has seen the new mesh.
	CHECK(near(rig.shape("other"), 0.0));
	rig.driver->set_active(true);

	MeshInstance3D *coat = memnew(MeshInstance3D);
	coat->set_mesh(make_mesh({ "up" }));
	rig.skeleton->add_child(coat);
	rig.pose(up);
	CHECK(near(coat->get_blend_shape_value(0), 1.0));

	TypedArray<NodePath> only_coat;
	only_coat.push_back(rig.driver->get_path_to(coat));
	rig.driver->set_meshes(only_coat);
	rig.pose(up);
	CHECK(near(coat->get_blend_shape_value(0), 1.0));
	CHECK(near(rig.shape("up"), 0.0));

	memdelete(coat);
	rig.pose(up); // Must not crash.
	CHECK(rig.driver->get_configuration_warnings().size() == 2);
}

TEST_CASE("[SceneTree][PoseDriver3D] Blend shapes renamed in the same mesh are followed by name") {
	const Ref<ArrayMesh> mesh = make_mesh({ "up", "spare", "own" });
	Rig rig(mesh);
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	rig.driver->add_pose(up, "up");
	rig.mesh->set_blend_shape_value(2, 0.3);
	rig.pose(up);
	CHECK(near(rig.mesh->get_blend_shape_value(0), 1.0));

	SUBCASE("The name moves to another shape") {
		mesh->set_blend_shape_name(0, "old");
		mesh->set_blend_shape_name(1, "up");
		rig.pose(up);
		CHECK(near(rig.mesh->get_blend_shape_value(0), 0.0));
		CHECK(near(rig.mesh->get_blend_shape_value(1), 1.0));
	}
	SUBCASE("The name disappears, then appears elsewhere") {
		mesh->set_blend_shape_name(0, "old");
		rig.pose(up);
		CHECK(near(rig.mesh->get_blend_shape_value(0), 0.0));
		CHECK(near(rig.mesh->get_blend_shape_value(1), 0.0));
		mesh->set_blend_shape_name(1, "up");
		rig.pose(up);
		CHECK(near(rig.mesh->get_blend_shape_value(0), 0.0));
		CHECK(near(rig.mesh->get_blend_shape_value(1), 1.0));
	}
	SUBCASE("The driver is switched off before it has seen the new names") {
		mesh->set_blend_shape_name(0, "old");
		mesh->set_blend_shape_name(1, "up");
		rig.driver->set_active(false);
		CHECK(near(rig.mesh->get_blend_shape_value(0), 0.0));
		CHECK(near(rig.mesh->get_blend_shape_value(1), 0.0));
	}
	SUBCASE("A shape that is not driven is renamed") {
		mesh->set_blend_shape_name(1, "other");
		rig.pose(up);
		CHECK(near(rig.mesh->get_blend_shape_value(0), 1.0));
		CHECK(near(rig.mesh->get_blend_shape_value(1), 0.0));
	}
	CHECK(near(rig.mesh->get_blend_shape_value(2), 0.3));
}

TEST_CASE("[SceneTree][PoseDriver3D] A missing blend shape is driven once a shape gets its name") {
	const Ref<ArrayMesh> mesh = make_mesh({ "other" });
	Rig rig(mesh);
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	rig.driver->add_pose(up, "up");
	rig.pose(up);
	CHECK(near(rig.mesh->get_blend_shape_value(0), 0.0));
	mesh->set_blend_shape_name(0, "up");
	rig.pose(up);
	CHECK(near(rig.mesh->get_blend_shape_value(0), 1.0));
}

TEST_CASE("[SceneTree][PoseDriver3D] Setups that cannot work drive nothing and say why") {
	Rig rig(make_mesh({ "up" }));
	const Quaternion up = rig.turned(Vector3(0, 0, 1), 90);
	CHECK(rig.driver->get_configuration_warnings().size() == 1); // No poses.
	rig.driver->add_pose(up, "up");
	CHECK(rig.driver->get_configuration_warnings().is_empty());

	rig.driver->add_pose(up, "up");
	rig.pose(up);
	CHECK(near(rig.shape("up"), 0.0));
	CHECK(rig.driver->get_configuration_warnings().size() == 1);

	rig.driver->set_pose_count(1);
	rig.driver->set_pose_blend_shape(0, "missing");
	CHECK(rig.driver->get_configuration_warnings().size() == 1);
	rig.driver->set_pose_blend_shape(0, "up");
	rig.driver->set_bone_name("nobody");
	rig.pose(up);
	CHECK(near(rig.shape("up"), 0.0));
	CHECK(rig.driver->get_configuration_warnings().size() == 1);
	rig.driver->set_bone_name("arm");
	rig.pose(up);
	CHECK(near(rig.shape("up"), 1.0));
}

} // namespace TestPoseDriver3D

#endif // _3D_DISABLED
