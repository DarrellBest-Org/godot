/**************************************************************************/
/*  limb_collision_solver_3d.h                                            */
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

#include "core/object/ref_counted.h"
#include "core/templates/local_vector.h"
#include "scene/3d/skeleton_3d.h"

// Keeps limbs of three bones (such as upper arm, forearm and hand) out of the skin around other bones of the same skeleton.
class LimbCollisionSolver3D : public RefCounted {
	GDCLASS(LimbCollisionSolver3D, RefCounted);

	// How much of the skin that a bent joint adds to a tube is there, from 0 to 1.
	struct Bend {
		double bend = 0.0;
		double close = 0.0; // How much of that is as at the full angle.
	};

	// The skin around a bone, as distances from the bone's Y axis: rows along it, columns around it.
	struct Tube {
		int bone = -1;
		double low = 0.0;
		double high = 0.0;
		int rows = 0;
		int columns = 0;
		bool ends = false;
		bool round = false;
		LocalVector<float> radii;
		LocalVector<float> rim; // The farthest that the skin is between a row and the next.
		double most = 0.0;

		// What is added when a joint bends.
		int bend_bone = -1;
		double bend_angle = 0.0;
		double full_angle = 0.0;
		LocalVector<float> bent;
		LocalVector<float> closed;
		Bend bend; // When it was last placed.

		bool placed = false;
		Transform3D pose;
		Transform3D last_pose;
		Transform3D to_local;
		Basis turn;
	};

	struct Ball {
		int bone = -1;
		Vector3 offset;
		double radius = 0.0;
		Vector3 from_end; // From the end bone, in the skeleton's space.
	};

	// A limb is described by three points: its middle joint, its end joint, and the tip.
	struct Points {
		Vector3 at[3];
		bool is_zero() const { return at[0] == Vector3() && at[1] == Vector3() && at[2] == Vector3(); }
	};

	struct Limb {
		int bones[3] = { -1, -1, -1 };
		LocalVector<double> radii;
		LocalVector<Ball> balls;

		Vector3 root;
		Vector3 ahead;
		double lengths[2] = {};
		double reach = 0.0;
		double wide = 0.0;

		bool has_pose = false;
		bool has_goal = false;
		bool has_shown = false;
		Points pose; // Where the animation had it.
		Vector3 last_root;
		Vector3 step;
		Points goal; // How far it has to be from there soon.
		Points offset; // How far it is from there.
		Points speed;
		Points shown; // The last two offsets, to move from one to the other when not every frame is solved.
		Points shown_before;
	};

	LocalVector<Tube> tubes;
	LocalVector<Limb> limbs;

	double margin = 0.002;
	double return_speed = 1.0;
	double max_end_bend = 0.95;
	int interval = 1;

	uint32_t frame = 0;
	double elapsed = 0.0;
	uint64_t skeleton_id = 0;

	static double _sample(const LocalVector<float> &p_table, double p_row, double p_column, int p_rows, int p_columns);
	static double _get_depth(const Tube &p_tube, const Bend &p_bend, const Vector3 &p_at, double p_radius);
	static Bend _get_bend(const Tube &p_tube, const Skeleton3D *p_skeleton);
	static void _update_reach(Tube &r_tube);

	void _place_tubes(const Skeleton3D *p_skeleton, bool p_moved);
	void _look_ahead(double p_frames);
	void _find_near(const Vector3 &p_point, double p_radius, LocalVector<uint32_t> &r_near) const;
	Vector3 _get_push(const LocalVector<uint32_t> &p_near, const Vector3 &p_point, double p_radius) const;
	void _solve_limb(const Limb &p_limb, const Points &p_pose, Points &r_offset) const;
	bool _update_limb(Skeleton3D *p_skeleton, Limb &r_limb, double p_delta);
	void _pose_limb(Skeleton3D *p_skeleton, const Limb &p_limb, const Points &p_offset, int p_step) const;
	bool _are_bones_valid(const Skeleton3D *p_skeleton) const;

protected:
	static void _bind_methods();

public:
	int add_tube(int p_bone, double p_low, double p_high, int p_columns, const PackedFloat32Array &p_radii, bool p_ends = false, bool p_round = false);
	void set_tube_bend(int p_tube, int p_bone, double p_angle, const PackedFloat32Array &p_radii, double p_full_angle, const PackedFloat32Array &p_full_radii);
	int get_tube_count() const;
	void clear_tubes();

	int add_limb(int p_upper, int p_lower, int p_end, const PackedFloat32Array &p_radii);
	void add_limb_ball(int p_limb, int p_bone, const Vector3 &p_offset, double p_radius);
	int get_limb_count() const;
	void clear_limbs();

	void set_margin(double p_margin);
	double get_margin() const;
	void set_return_speed(double p_speed);
	double get_return_speed() const;
	void set_max_end_bend(double p_angle);
	double get_max_end_bend() const;
	void set_interval(int p_interval);
	int get_interval() const;

	void solve(Skeleton3D *p_skeleton, double p_delta);
	void reset();
	double get_limb_depth(Skeleton3D *p_skeleton, int p_limb) const;

	LimbCollisionSolver3D();
};
