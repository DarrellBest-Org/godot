/**************************************************************************/
/*  test_limb_collision_solver_3d.cpp                                     */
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

TEST_FORCE_LINK(test_limb_collision_solver_3d)

#ifndef _3D_DISABLED

#include "scene/3d/limb_collision_solver_3d.h"
#include "scene/3d/skeleton_3d.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"

namespace TestLimbCollisionSolver3D {

static constexpr double FRAME = 1.0 / 60.0;

static PackedFloat32Array filled(int p_size, float p_value) {
	PackedFloat32Array out;
	out.resize(p_size);
	out.fill(p_value);
	return out;
}

// A trunk 0.6 m high and 0.15 m thick, and an arm that hangs down beside it.
struct Rig {
	Skeleton3D *skeleton = memnew(Skeleton3D);
	Ref<LimbCollisionSolver3D> solver;
	int trunk = -1;
	int upper = -1;
	int lower = -1;
	int hand = -1;

	Rig(bool p_round = false) {
		SceneTree::get_singleton()->get_root()->add_child(skeleton);
		trunk = skeleton->add_bone("trunk");
		upper = add("upper", trunk, Transform3D(Basis(Vector3(0, 0, 1), Math::PI), Vector3(0.2, 0.5, 0)));
		lower = add("lower", upper, Transform3D(Basis(), Vector3(0, 0.3, 0)));
		hand = add("hand", lower, Transform3D(Basis(), Vector3(0, 0.25, 0)));
		skeleton->reset_bone_poses();
		solver.instantiate();
		solver->add_tube(trunk, 0.0, 0.6, 8, filled(24, 0.15f), false, p_round);
		solver->add_limb(upper, lower, hand, filled(3, 0.03f));
		solver->add_limb_ball(0, hand, Vector3(0, 0.08, 0), 0.03);
	}

	~Rig() {
		memdelete(skeleton);
	}

	int add(const String &p_name, int p_parent, const Transform3D &p_rest) {
		const int bone = skeleton->add_bone(p_name);
		skeleton->set_bone_parent(bone, p_parent);
		skeleton->set_bone_rest(bone, p_rest);
		return bone;
	}

	// Bends the elbow, towards the trunk, and swings the arm to the front.
	void pose(double p_elbow, double p_front = 0.0) {
		skeleton->set_bone_pose_rotation(upper, Quaternion(Vector3(1, 0, 0), Math::deg_to_rad(p_front)) * skeleton->get_bone_rest(upper).basis.get_rotation_quaternion());
		skeleton->set_bone_pose_rotation(lower, Quaternion(Vector3(0, 0, 1), -Math::deg_to_rad(p_elbow)));
		skeleton->set_bone_pose_rotation(hand, Quaternion());
	}

	Vector3 at(int p_bone) const {
		return skeleton->get_bone_global_pose(p_bone).origin;
	}

	double depth() const {
		return solver->get_limb_depth(skeleton, 0);
	}
};

TEST_CASE("[SceneTree][LimbCollisionSolver3D] A limb that touches nothing stays exactly as it is") {
	Rig rig;
	rig.pose(5);
	const Quaternion before[3] = { rig.skeleton->get_bone_pose_rotation(rig.upper), rig.skeleton->get_bone_pose_rotation(rig.lower), rig.skeleton->get_bone_pose_rotation(rig.hand) };
	for (int i = 0; i < 5; i++) {
		rig.solver->solve(rig.skeleton, FRAME);
	}
	CHECK(rig.skeleton->get_bone_pose_rotation(rig.upper) == before[0]);
	CHECK(rig.skeleton->get_bone_pose_rotation(rig.lower) == before[1]);
	CHECK(rig.skeleton->get_bone_pose_rotation(rig.hand) == before[2]);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] A limb in a tube comes to lie on it, with its lengths kept") {
	for (int round = 0; round < 2; round++) {
		Rig rig(round == 1);
		rig.pose(60);
		CHECK(rig.depth() > 0.1);
		rig.solver->solve(rig.skeleton, FRAME);
		CHECK(rig.depth() < 0.001);
		CHECK(rig.at(rig.upper).distance_to(rig.at(rig.lower)) == doctest::Approx(0.3).epsilon(0.001));
		CHECK(rig.at(rig.lower).distance_to(rig.at(rig.hand)) == doctest::Approx(0.25).epsilon(0.001));
		// Not farther than needed.
		const Vector3 hand = rig.at(rig.hand);
		CHECK(Vector2(hand.x, hand.z).length() < 0.25);
		const Vector3 fore = (hand - rig.at(rig.lower)).normalized();
		CHECK(fore.angle_to(rig.skeleton->get_bone_global_pose(rig.hand).basis.get_column(1)) < rig.solver->get_max_end_bend() + 0.01);
	}
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] A tube that ends lets go past its end") {
	Rig rig;
	rig.pose(60, 170); // Up over the trunk's end.
	CHECK(rig.depth() == 0.0);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] The skin that a bent joint adds counts") {
	Rig rig;
	const int knee = rig.add("knee", rig.trunk, Transform3D());
	rig.skeleton->reset_bone_poses();
	rig.solver->set_tube_bend(0, knee, Math::PI / 2.0, filled(24, 0.05f), Math::PI, filled(24, 0.1f));
	rig.pose(60);
	const double straight = rig.depth();
	double depths[3];
	for (int i = 0; i < 3; i++) {
		rig.pose(60);
		rig.skeleton->set_bone_pose_rotation(knee, Quaternion(Vector3(1, 0, 0), Math::PI / 2.0 * i * 0.99));
		rig.solver->reset();
		rig.solver->solve(rig.skeleton, FRAME);
		const Vector3 hand = rig.at(rig.hand);
		depths[i] = Vector2(hand.x, hand.z).length();
	}
	CHECK(straight > 0.1);
	CHECK(depths[1] > depths[0] + 0.03);
	CHECK(depths[2] > depths[1] + 0.03);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] The depth is that of the pose of now, solved or not") {
	Rig rig;
	const int knee = rig.add("knee", rig.trunk, Transform3D());
	rig.skeleton->reset_bone_poses();
	rig.solver->set_tube_bend(0, knee, Math::PI / 2.0, filled(24, 0.05f), Math::PI, filled(24, 0.1f));
	const Quaternion half = Quaternion(Vector3(1, 0, 0), Math::PI / 2.0);
	const Quaternion most = Quaternion(Vector3(1, 0, 0), Math::PI * 0.999);

	// Before anything was solved.
	rig.pose(60);
	const double straight = rig.depth();
	rig.skeleton->set_bone_pose_rotation(knee, half);
	const double bent = rig.depth();
	rig.skeleton->set_bone_pose_rotation(knee, most);
	const double closed = rig.depth();
	CHECK(straight > 0.1);
	CHECK(bent > straight + 0.03);
	CHECK(closed > bent + 0.03);

	// After a solve with the joint closed, and with another skeleton that was never solved.
	rig.solver->solve(rig.skeleton, FRAME);
	rig.pose(60);
	CHECK(rig.depth() == doctest::Approx(closed));
	rig.skeleton->set_bone_pose_rotation(knee, half);
	CHECK(rig.depth() == doctest::Approx(bent));
	rig.skeleton->set_bone_pose_rotation(knee, Quaternion());
	CHECK(rig.depth() == doctest::Approx(straight));
	Rig other;
	other.add("knee", other.trunk, Transform3D());
	other.skeleton->reset_bone_poses();
	other.pose(60);
	rig.skeleton->set_bone_pose_rotation(knee, most);
	CHECK(rig.solver->get_limb_depth(other.skeleton, 0) == doctest::Approx(straight));

	// Asking does not change what is solved next.
	Rig asked;
	Rig silent;
	for (int i = 0; i < 20; i++) {
		asked.pose(20 + i * 2);
		silent.pose(20 + i * 2);
		asked.depth();
		asked.solver->solve(asked.skeleton, FRAME);
		silent.solver->solve(silent.skeleton, FRAME);
		asked.depth();
	}
	CHECK(asked.at(asked.hand) == silent.at(silent.hand));
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] A hand led through a tube goes around it without a jump, and back to the pose") {
	Rig rig;
	Vector3 last;
	double farthest = 0.0;
	double deepest = 0.0;
	for (int i = 0; i < 180; i++) {
		rig.pose(60, 60.0 - i * 120.0 / 179.0);
		rig.solver->solve(rig.skeleton, FRAME);
		const Vector3 hand = rig.at(rig.hand);
		if (i > 0) {
			farthest = MAX(farthest, (double)hand.distance_to(last));
		}
		deepest = MAX(deepest, rig.depth());
		last = hand;
	}
	CHECK(farthest < 0.04);
	CHECK(deepest < 0.005);

	for (int i = 0; i < 120; i++) {
		rig.pose(5);
		rig.solver->solve(rig.skeleton, FRAME);
	}
	const Vector3 back = rig.at(rig.hand);
	rig.pose(5);
	CHECK(back.distance_to(rig.at(rig.hand)) < 0.001);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] Bringing the skeleton up to date within a frame changes nothing") {
	Rig rig;
	for (int i = 0; i < 20; i++) {
		rig.pose(20 + i);
		rig.solver->solve(rig.skeleton, FRAME);
	}
	const Vector3 hand = rig.at(rig.hand);
	rig.pose(39);
	rig.solver->solve(rig.skeleton, 0.0);
	CHECK(rig.at(rig.hand).distance_to(hand) < 0.0005);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] With an interval the limb still moves in every frame") {
	Rig rig;
	rig.solver->set_interval(2);
	Vector3 last;
	double farthest = 0.0;
	double least = 1.0;
	for (int i = 0; i < 60; i++) {
		rig.pose(30 + i * 0.5);
		rig.solver->solve(rig.skeleton, FRAME);
		const Vector3 elbow = rig.at(rig.lower);
		if (i > 30) {
			farthest = MAX(farthest, (double)elbow.distance_to(last));
			least = MIN(least, (double)elbow.distance_to(last));
		}
		last = elbow;
	}
	CHECK(rig.depth() < 0.01);
	CHECK(least > 0.0);
	CHECK(farthest < 0.01);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] After a reset nothing of the last pose is left, in a skipped frame either") {
	for (const int interval : { 1, 2, 4 }) {
		for (int phase = 0; phase < interval; phase++) {
			for (const double delta : { FRAME, 0.0 }) {
				Rig rig;
				rig.solver->set_interval(interval);
				for (int i = 0; i < 12 + phase; i++) {
					rig.pose(60);
					rig.solver->solve(rig.skeleton, FRAME);
				}
				// From inside the trunk to a pose that touches nothing: it stays as it is, now and in the frames after.
				rig.solver->reset();
				for (int i = 0; i < 6; i++) {
					rig.pose(5);
					const Vector3 hand = rig.at(rig.hand);
					rig.solver->solve(rig.skeleton, i == 0 ? delta : FRAME);
					CHECK(rig.at(rig.hand).distance_to(hand) < 0.00001);
				}
				// And from there into the trunk: it comes out at once, and stays out.
				rig.solver->reset();
				for (int i = 0; i < 6; i++) {
					rig.pose(60);
					rig.solver->solve(rig.skeleton, i == 0 ? delta : FRAME);
					CHECK(rig.depth() < 0.001);
				}
			}
		}
	}
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] Times and settings that are not finite are refused") {
	Rig rig;
	const double speed = rig.solver->get_return_speed();
	const double bend = rig.solver->get_max_end_bend();
	rig.pose(60);
	rig.solver->solve(rig.skeleton, FRAME);
	const Vector3 out = rig.at(rig.hand);
	ERR_PRINT_OFF;
	for (const double wrong : { Math::NaN, Math::INF, -Math::INF }) {
		rig.solver->set_return_speed(wrong);
		rig.solver->set_max_end_bend(wrong);
		CHECK(rig.solver->get_return_speed() == speed);
		CHECK(rig.solver->get_max_end_bend() == bend);
		rig.pose(60);
		const Vector3 hand = rig.at(rig.hand);
		rig.solver->solve(rig.skeleton, wrong);
		CHECK(rig.at(rig.hand) == hand);
	}
	ERR_PRINT_ON;
	rig.pose(60);
	rig.solver->solve(rig.skeleton, FRAME);
	CHECK(rig.at(rig.hand).distance_to(out) < 0.001);
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] Wrong descriptions are refused") {
	Rig rig;
	ERR_PRINT_OFF;
	CHECK(rig.solver->add_tube(-1, 0.0, 1.0, 8, filled(24, 0.1f)) == -1);
	CHECK(rig.solver->add_tube(0, 1.0, 1.0, 8, filled(24, 0.1f)) == -1);
	CHECK(rig.solver->add_tube(0, 0.0, 1.0, 8, filled(8, 0.1f)) == -1);
	CHECK(rig.solver->add_tube(0, 0.0, 1.0, 8, filled(23, 0.1f)) == -1);
	CHECK(rig.solver->add_tube(0, 0.0, 1.0, 8, PackedFloat32Array()) == -1);
	for (const int columns : { INT_MAX, INT_MAX - 1, INT_MAX / 2 + 1, INT_MAX / 2, 0, -8, INT_MIN }) {
		CHECK(rig.solver->add_tube(0, 0.0, 1.0, columns, PackedFloat32Array()) == -1);
		CHECK(rig.solver->add_tube(0, 0.0, 1.0, columns, filled(24, 0.1f)) == -1);
	}
	for (const double wrong : { Math::NaN, Math::INF, -Math::INF }) {
		PackedFloat32Array radii = filled(24, 0.1f);
		radii.set(13, wrong);
		CHECK(rig.solver->add_tube(0, 0.0, 1.0, 8, radii) == -1);
		CHECK(rig.solver->add_tube(0, wrong, 1.0, 8, filled(24, 0.1f)) == -1);
		CHECK(rig.solver->add_tube(0, 0.0, wrong, 8, filled(24, 0.1f)) == -1);
		CHECK(rig.solver->add_limb(rig.upper, rig.lower, rig.hand, filled(3, wrong)) == -1);
		// None of these may change the tube, the limb or the margin.
		rig.pose(60);
		const double depth = rig.depth();
		rig.solver->set_tube_bend(0, rig.hand, 1.0, radii, 2.0, filled(24, 0.1f));
		rig.solver->set_tube_bend(0, rig.hand, 1.0, filled(24, 0.1f), 2.0, radii);
		rig.solver->set_tube_bend(0, rig.hand, 1.0, filled(24, 0.1f), wrong, filled(24, 0.1f));
		rig.solver->add_limb_ball(0, rig.hand, Vector3(0, wrong, 0), 0.03);
		rig.solver->add_limb_ball(0, rig.hand, Vector3(), wrong);
		rig.solver->set_margin(wrong);
		rig.skeleton->set_bone_pose_rotation(rig.hand, Quaternion(Vector3(0, 1, 0), 1.5));
		CHECK(rig.depth() == doctest::Approx(depth));
	}
	CHECK(rig.solver->add_limb(rig.upper, -1, rig.hand, filled(3, 0.1f)) == -1);
	CHECK(rig.solver->add_limb(rig.upper, rig.lower, rig.hand, filled(1, 0.1f)) == -1);
	CHECK(rig.solver->get_tube_count() == 1);
	CHECK(rig.solver->get_limb_count() == 1);
	rig.solver->set_interval(0);
	CHECK(rig.solver->get_interval() == 1);

	// A bone that this skeleton does not have: nothing moves.
	CHECK(rig.solver->add_tube(99, 0.0, 1.0, 8, filled(24, 0.1f)) == 1);
	rig.pose(60);
	const Vector3 hand = rig.at(rig.hand);
	rig.solver->solve(rig.skeleton, FRAME);
	CHECK(rig.at(rig.hand) == hand);
	rig.solver->solve(nullptr, FRAME);
	ERR_PRINT_ON;
}

TEST_CASE("[SceneTree][LimbCollisionSolver3D] A limb without length or balls does no harm") {
	Rig rig;
	rig.solver->clear_limbs();
	rig.solver->add_limb(rig.upper, rig.lower, rig.hand, filled(2, 0.03f));
	rig.pose(40);
	CHECK(rig.depth() > 0.05);
	rig.solver->solve(rig.skeleton, FRAME);
	CHECK(rig.depth() < 0.001);
	rig.skeleton->set_bone_pose_position(rig.hand, Vector3());
	rig.solver->solve(rig.skeleton, FRAME);
	CHECK(rig.at(rig.hand).is_finite());
}

} // namespace TestLimbCollisionSolver3D

#endif // _3D_DISABLED
