/**************************************************************************/
/*  limb_collision_solver_3d.cpp                                          */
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

#include "limb_collision_solver_3d.h"

#include "core/object/class_db.h"
#include "core/templates/safe_refcount.h"

static constexpr int ROUNDS = 8;
static constexpr double END_SLOPE = 2.0; // Where a tube ends, one metre from its end lets a point be this many metres deep.
static constexpr double MAX_TIP_TURN = 1.1; // The most (radians) that the end bone turns away from where the pose points it.
static constexpr double RETURN_TIME = 0.12; // Seconds in which most of the way back to the pose is done.
static constexpr double AHEAD = 0.08; // Seconds that a limb looks ahead, and takes to give way.
static constexpr double JUMP_DISTANCE = 0.3; // Metres that an end joint moves in one frame only when the animation jumps.
static constexpr double JUMP_ACCELERATION = 150.0; // Metres a second, every second, that it reaches only then.
static constexpr double ROOM = 0.05; // Metres that a push moves a limb at most before what is near it is looked for again.

static Quaternion _get_rotation_between(const Vector3 &p_from, const Vector3 &p_to) {
	const Vector3 from = p_from.normalized();
	const Vector3 to = p_to.normalized();
	return from.is_zero_approx() || to.is_zero_approx() ? Quaternion() : Quaternion(from, to);
}

static bool _are_finite(const PackedFloat32Array &p_values) {
	for (const float value : p_values) {
		if (!Math::is_finite(value)) {
			return false;
		}
	}
	return true;
}

// Between the four nearest values.
double LimbCollisionSolver3D::_sample(const LocalVector<float> &p_table, double p_row, double p_column, int p_rows, int p_columns) {
	const int row = MIN((int)p_row, p_rows - 2);
	const int column = (int)p_column % p_columns;
	const int next = (column + 1) % p_columns;
	const double part = p_column - Math::floor(p_column);
	const float *first = &p_table[row * p_columns];
	const float *second = first + p_columns;
	return Math::lerp(Math::lerp((double)first[column], (double)first[next], part), Math::lerp((double)second[column], (double)second[next], part), p_row - row);
}

// How deep a ball is in a tube, at a point of the bone's space. Not above 0 when it is outside.
double LimbCollisionSolver3D::_get_depth(const Tube &p_tube, const Bend &p_bend, const Vector3 &p_at, double p_radius) {
	const double level = CLAMP((double)p_at.y, p_tube.low, p_tube.high);
	const double over = p_at.y - level;
	if (over != 0.0 && !p_tube.round) {
		return 0.0;
	}
	const double away = Math::sqrt((double)p_at.x * p_at.x + (double)p_at.z * p_at.z + over * over);
	if (away > p_tube.most + p_radius) {
		return 0.0;
	}
	const double row = (level - p_tube.low) / (p_tube.high - p_tube.low) * (p_tube.rows - 1);
	if (away > p_tube.rim[MIN((int)row, p_tube.rows - 2)] + p_radius) {
		return 0.0;
	}
	const double column = Math::fposmod(Math::atan2((double)p_at.x, (double)p_at.z) / Math::TAU, 1.0) * p_tube.columns;
	double skin = _sample(p_tube.radii, row, column, p_tube.rows, p_tube.columns);
	if (p_bend.bend > 0.0) {
		double more = _sample(p_tube.bent, row, column, p_tube.rows, p_tube.columns);
		if (p_bend.close > 0.0) {
			more = Math::lerp(more, _sample(p_tube.closed, row, column, p_tube.rows, p_tube.columns), p_bend.close);
		}
		skin += p_bend.bend * more;
	}
	const double depth = skin + p_radius - away;
	return p_tube.ends && !p_tube.round ? MIN(depth, (p_tube.high - p_at.y) * END_SLOPE) : depth;
}

// How much of what a bent joint adds to a tube is there in the skeleton's pose of now.
LimbCollisionSolver3D::Bend LimbCollisionSolver3D::_get_bend(const Tube &p_tube, const Skeleton3D *p_skeleton) {
	Bend out;
	if (p_tube.bend_bone >= 0) {
		const double angle = p_skeleton->get_bone_pose_rotation(p_tube.bend_bone).angle_to(p_skeleton->get_bone_rest(p_tube.bend_bone).basis.get_rotation_quaternion());
		out.bend = Math::smoothstep(0.0, p_tube.bend_angle, angle);
		out.close = p_tube.full_angle > p_tube.bend_angle ? CLAMP(Math::inverse_lerp(p_tube.bend_angle, p_tube.full_angle, angle), 0.0, 1.0) : 0.0;
	}
	return out;
}

void LimbCollisionSolver3D::_update_reach(Tube &r_tube) {
	r_tube.rim.resize(r_tube.rows);
	r_tube.most = 0.0;
	for (int row = 0; row < r_tube.rows; row++) {
		float widest = 0.0f;
		for (int column = 0; column < r_tube.columns; column++) {
			const int i = row * r_tube.columns + column;
			const float more = r_tube.bend_bone < 0 ? 0.0f : MAX(0.0f, MAX(r_tube.bent[i], r_tube.closed[i]));
			widest = MAX(widest, r_tube.radii[i] + more);
		}
		if (row > 0) {
			r_tube.rim[row - 1] = MAX(r_tube.rim[row - 1], widest);
		}
		r_tube.rim[row] = widest;
		r_tube.most = MAX(r_tube.most, (double)widest);
	}
}

void LimbCollisionSolver3D::_place_tubes(const Skeleton3D *p_skeleton, bool p_moved) {
	for (Tube &tube : tubes) {
		const Transform3D pose = p_skeleton->get_bone_global_pose(tube.bone);
		if (p_moved || !tube.placed) {
			tube.last_pose = tube.placed ? tube.pose : pose;
		}
		tube.pose = pose;
		tube.placed = true;
		tube.bend = _get_bend(tube, p_skeleton);

	}
}

// Where the tubes are so many frames from now, if they go on as they do.
void LimbCollisionSolver3D::_look_ahead(double p_frames) {
	for (Tube &tube : tubes) {
		const Transform3D pose = p_frames > 0.0 ? tube.last_pose.interpolate_with(tube.pose, 1.0 + p_frames) : tube.pose;
		tube.to_local = pose.affine_inverse();
		tube.turn = pose.basis.orthonormalized();
	}
}

// The tubes that a ball can touch, with some room for what it is pushed in one go.
void LimbCollisionSolver3D::_find_near(const Vector3 &p_point, double p_radius, LocalVector<uint32_t> &r_near) const {
	r_near.clear();
	for (uint32_t i = 0; i < tubes.size(); i++) {
		const Tube &tube = tubes[i];
		const Vector3 at = tube.to_local.xform(p_point);
		const double level = CLAMP((double)at.y, tube.low, tube.high);
		if (Math::abs(at.y - level) < p_radius + ROOM && at.distance_to(Vector3(0, level, 0)) < tube.most + p_radius + ROOM) {
			r_near.push_back(i);
		}
	}
}

// The way out of the tubes for a ball at a point of the skeleton's space, or zero.
Vector3 LimbCollisionSolver3D::_get_push(const LocalVector<uint32_t> &p_near, const Vector3 &p_point, double p_radius) const {
	Vector3 push;
	for (const uint32_t i : p_near) {
		const Tube &tube = tubes[i];
		const Vector3 at = tube.to_local.xform(p_point + push);
		const double depth = _get_depth(tube, tube.bend, at, p_radius);
		if (depth > 0.0) {
			Vector3 away(at.x, 0, at.z);
			if (tube.round) {
				away.y = at.y - CLAMP((double)at.y, tube.low, tube.high);
			}
			away = away.length_squared() > 1e-8 ? away.normalized() : Vector3(0, 0, 1);
			push += tube.turn.xform(away) * depth;
		}
	}
	return push;
}

// Changes how far the limb is from its pose until it is out of the tubes.
void LimbCollisionSolver3D::_solve_limb(const Limb &p_limb, const Points &p_pose, Points &r_offset) const {
	const double upper_length = p_limb.lengths[0];
	const double lower_length = p_limb.lengths[1];
	Vector3 middle = p_pose.at[0] + r_offset.at[0];
	Vector3 end = p_pose.at[1] + r_offset.at[1];
	Vector3 tip = p_pose.at[2] + r_offset.at[2];
	LocalVector<uint32_t> near_lower;
	LocalVector<uint32_t> near_end;
	bool still = r_offset.is_zero();

	for (int round = 0; round < ROUNDS; round++) {
		bool moved = false;
		if (round == 0 || !near_lower.is_empty() || !near_end.is_empty()) {
			_find_near((middle + end) * 0.5, 0.5 * lower_length + p_limb.radii[0] + margin, near_lower);
			_find_near((end + tip) * 0.5, p_limb.wide + margin, near_end);
		}
		if (near_lower.is_empty() && near_end.is_empty() && still) {
			break;
		}

		if (!near_lower.is_empty()) {
			for (uint32_t i = 0; i < p_limb.radii.size(); i++) {
				const double at = i / (p_limb.radii.size() - 1.0);
				const Vector3 push = _get_push(near_lower, middle.lerp(end, at), p_limb.radii[i] + margin);
				if (push != Vector3()) {
					moved = true;
					const double share = (1.0 - at) * (1.0 - at) + at * at;
					middle += push * ((1.0 - at) / share);
					end += push * (at / share);
					tip += push * (at / share);
				}
			}
		}
		if (!near_end.is_empty()) {
			Quaternion turn = _get_rotation_between(p_limb.ahead, tip - end);
			for (const Ball &ball : p_limb.balls) {
				const Vector3 push = _get_push(near_end, end + turn.xform(ball.from_end), ball.radius + margin);
				if (push != Vector3()) {
					moved = true;
					const double at = CLAMP(ball.from_end.dot(p_limb.ahead) / p_limb.reach, 0.0, 1.0);
					const double share = (1.0 - at) * (1.0 - at) + at * at;
					end += push * ((1.0 - at) / share);
					tip += push * (at / share);
					turn = _get_rotation_between(p_limb.ahead, tip - end);
				}
			}
		}
		if (!moved && (still || round > 0)) {
			break;
		}
		still = false;

		// Bones keep their lengths, and the end bone turns only so far.
		const double longest = 0.999 * (upper_length + lower_length);
		const double away = p_limb.root.distance_to(end);
		if (away > longest) {
			const Vector3 back = (p_limb.root - end) * (1.0 - longest / away);
			end += back;
			tip += back;
		}
		for (int i = 0; i < 3; i++) {
			middle = end + (middle - end).normalized() * lower_length;
			middle = p_limb.root + (middle - p_limb.root).normalized() * upper_length;
		}
		const Vector3 kept = middle + (end - middle).normalized() * lower_length;
		tip += kept - end;
		end = kept;
		Vector3 way = (tip - end).normalized();
		const double turned = p_limb.ahead.angle_to(way);
		if (turned > MAX_TIP_TURN) {
			way = p_limb.ahead.slerp(way, MAX_TIP_TURN / turned);
		}
		const Vector3 lower = (end - middle).normalized();
		const double bend = lower.angle_to(way);
		const double most = MAX(max_end_bend, (double)(p_pose.at[1] - p_pose.at[0]).angle_to(p_limb.ahead));
		if (bend > most) {
			way = lower.slerp(way, most / bend);
		}
		tip = end + way * p_limb.reach;
	}
	if (still) {
		return;
	}
	r_offset.at[0] = middle - p_pose.at[0];
	r_offset.at[1] = end - p_pose.at[1];
	r_offset.at[2] = tip - p_pose.at[2];
}

bool LimbCollisionSolver3D::_update_limb(Skeleton3D *p_skeleton, Limb &r_limb, double p_delta) {
	const Vector3 root = p_skeleton->get_bone_global_pose(r_limb.bones[0]).origin;
	const Vector3 middle = p_skeleton->get_bone_global_pose(r_limb.bones[1]).origin;
	const Transform3D end = p_skeleton->get_bone_global_pose(r_limb.bones[2]);
	r_limb.root = root;
	r_limb.lengths[0] = root.distance_to(middle);
	r_limb.lengths[1] = middle.distance_to(end.origin);
	r_limb.ahead = end.basis.get_column(1).normalized();
	if (r_limb.lengths[0] < CMP_EPSILON || r_limb.lengths[1] < CMP_EPSILON || r_limb.ahead.is_zero_approx()) {
		return false; // Folded up to nothing, so it has no direction.
	}
	r_limb.reach = 0.05;
	for (Ball &ball : r_limb.balls) {
		ball.from_end = p_skeleton->get_bone_global_pose(ball.bone).xform(ball.offset) - end.origin;
		r_limb.reach = MAX(r_limb.reach, (double)ball.from_end.length());
	}
	r_limb.wide = 0.0; // Of a ball around the end bone, whose middle is halfway to the tip.
	for (const Ball &ball : r_limb.balls) {
		r_limb.wide = MAX(r_limb.wide, ball.from_end.distance_to(r_limb.ahead * (r_limb.reach * 0.5)) + ball.radius);
	}

	const Points pose = { { middle, end.origin, end.origin + r_limb.ahead * r_limb.reach } };
	bool jumped = false;
	if (r_limb.has_pose) {
		const Vector3 step = pose.at[1] - r_limb.pose.at[1];
		jumped = step.length() > JUMP_DISTANCE || (p_delta > 0.0 && (step - r_limb.step).length() > JUMP_ACCELERATION * p_delta * p_delta);
	}

	Points offset;
	if (return_speed > 0.0 && r_limb.has_goal && p_delta == 0.0) { // The skeleton is brought up to date within a frame.
		offset = r_limb.offset;
		_look_ahead(0.0);
		_solve_limb(r_limb, pose, offset);
	} else if (return_speed > 0.0 && r_limb.has_goal && !jumped) {
		// Where it will have to be: from where it had to be, on the way back to the pose.
		const double later = AHEAD / p_delta;
		Points then;
		for (int i = 0; i < 3; i++) {
			then.at[i] = pose.at[i] + (pose.at[i] - r_limb.pose.at[i]) * later;
			const Vector3 &goal = r_limb.goal.at[i];
			if (goal.length() > 1e-4) {
				offset.at[i] = goal - (goal * (1.0 - Math::exp(-p_delta / RETURN_TIME))).limit_length(return_speed * p_delta);
			}
		}
		r_limb.root += (root - r_limb.last_root) * later;
		_look_ahead(later);
		_solve_limb(r_limb, then, offset);
		r_limb.root = root;
		r_limb.goal = offset;
		// A spring that is as late as that is early.
		const double fade = Math::exp(-2.0 / AHEAD * p_delta);
		for (int i = 0; i < 3; i++) {
			const Vector3 off = r_limb.offset.at[i] - offset.at[i];
			const Vector3 step = (r_limb.speed.at[i] + off * (2.0 / AHEAD)) * p_delta;
			r_limb.speed.at[i] = (r_limb.speed.at[i] - step * (2.0 / AHEAD)) * fade;
			offset.at[i] += (off + step) * fade;
			if (offset.at[i].length() < 1e-4 && r_limb.goal.at[i] == Vector3()) {
				offset.at[i] = Vector3();
			}
		}
		// What still touches has to give way now.
		const Points eased = offset;
		_look_ahead(0.0);
		_solve_limb(r_limb, pose, offset);
		for (int i = 0; i < 3; i++) {
			r_limb.speed.at[i] += (offset.at[i] - eased.at[i]) * (0.5 / p_delta);
		}
	} else {
		_look_ahead(0.0);
		_solve_limb(r_limb, pose, offset);
		r_limb.goal = offset;
		r_limb.has_goal = true;
		r_limb.speed = Points();
	}
	r_limb.offset = offset;
	if (p_delta > 0.0 || !r_limb.has_pose) {
		r_limb.step = r_limb.has_pose && !jumped ? pose.at[1] - r_limb.pose.at[1] : Vector3();
		r_limb.pose = pose;
		r_limb.last_root = root;
		r_limb.has_pose = true;
	}
	r_limb.shown_before = r_limb.has_shown ? r_limb.shown : offset;
	r_limb.shown = offset;
	r_limb.has_shown = true;
	return true;
}

// Moves the limb's points by so much, or on the way there from the last time: the step counts the frames since.
void LimbCollisionSolver3D::_pose_limb(Skeleton3D *p_skeleton, const Limb &p_limb, const Points &p_offset, int p_step) const {
	Points offset = p_offset;
	if (interval > 1) {
		for (int i = 0; i < 3; i++) {
			offset.at[i] = p_limb.shown_before.at[i].lerp(p_offset.at[i], (p_step + 1.0) / interval);
		}
	}
	if (offset.is_zero()) {
		return;
	}
	const Transform3D upper = p_skeleton->get_bone_global_pose(p_limb.bones[0]);
	const Transform3D lower = p_skeleton->get_bone_global_pose(p_limb.bones[1]);
	const Transform3D end = p_skeleton->get_bone_global_pose(p_limb.bones[2]);
	const Vector3 ahead = end.basis.get_column(1).normalized();
	const int parent = p_skeleton->get_bone_parent(p_limb.bones[0]);
	const Quaternion above = parent < 0 ? Quaternion() : p_skeleton->get_bone_global_pose(parent).basis.get_rotation_quaternion();
	const Vector3 new_middle = lower.origin + offset.at[0];
	const Vector3 new_end = end.origin + offset.at[1];
	const Vector3 new_tip = end.origin + ahead * p_limb.reach + offset.at[2];
	const Quaternion first = _get_rotation_between(lower.origin - upper.origin, new_middle - upper.origin) * upper.basis.get_rotation_quaternion();
	const Quaternion second = _get_rotation_between(end.origin - lower.origin, new_end - new_middle) * lower.basis.get_rotation_quaternion();
	const Quaternion third = _get_rotation_between(ahead, new_tip - new_end) * end.basis.get_rotation_quaternion();
	p_skeleton->set_bone_pose_rotation(p_limb.bones[0], above.inverse() * first);
	p_skeleton->set_bone_pose_rotation(p_limb.bones[1], first.inverse() * second);
	p_skeleton->set_bone_pose_rotation(p_limb.bones[2], second.inverse() * third);
}

bool LimbCollisionSolver3D::_are_bones_valid(const Skeleton3D *p_skeleton) const {
	const int count = p_skeleton->get_bone_count();
	for (const Tube &tube : tubes) {
		ERR_FAIL_COND_V_MSG(tube.bone >= count || tube.bend_bone >= count, false, "A tube is on a bone that the skeleton does not have.");
	}
	for (const Limb &limb : limbs) {
		for (const int bone : limb.bones) {
			ERR_FAIL_COND_V_MSG(bone >= count, false, "A limb has a bone that the skeleton does not have.");
		}
		for (const Ball &ball : limb.balls) {
			ERR_FAIL_COND_V_MSG(ball.bone >= count, false, "A ball of a limb is on a bone that the skeleton does not have.");
		}
	}
	return true;
}

int LimbCollisionSolver3D::add_tube(int p_bone, double p_low, double p_high, int p_columns, const PackedFloat32Array &p_radii, bool p_ends, bool p_round) {
	ERR_FAIL_COND_V(p_bone < 0, -1);
	ERR_FAIL_COND_V_MSG(!(p_low < p_high), -1, "A tube must be higher at its end than at its start.");
	ERR_FAIL_COND_V_MSG(p_columns < 3, -1, "A tube needs at least 3 columns.");
	ERR_FAIL_COND_V_MSG(p_radii.size() / p_columns < 2 || p_radii.size() % p_columns != 0, -1, "A tube needs at least 2 rows, each with a radius for every column.");
	ERR_FAIL_COND_V_MSG(!Math::is_finite(p_high - p_low) || !_are_finite(p_radii), -1, "The ends and radii of a tube must be finite.");
	Tube tube;
	tube.bone = p_bone;
	tube.low = p_low;
	tube.high = p_high;
	tube.columns = p_columns;
	tube.rows = p_radii.size() / p_columns;
	tube.ends = p_ends;
	tube.round = p_round;
	tube.radii = p_radii;
	_update_reach(tube);
	tubes.push_back(tube);
	return tubes.size() - 1;
}

void LimbCollisionSolver3D::set_tube_bend(int p_tube, int p_bone, double p_angle, const PackedFloat32Array &p_radii, double p_full_angle, const PackedFloat32Array &p_full_radii) {
	ERR_FAIL_INDEX(p_tube, (int)tubes.size());
	ERR_FAIL_COND(p_bone < 0);
	Tube &tube = tubes[p_tube];
	ERR_FAIL_COND_MSG(!(p_angle > 0.0) || !(p_full_angle >= p_angle), "The angles of a bend must be above 0, and the second not below the first.");
	ERR_FAIL_COND_MSG(p_radii.size() != (int)tube.radii.size() || p_full_radii.size() != (int)tube.radii.size(), "A bend needs as many values as the tube has radii.");
	ERR_FAIL_COND_MSG(!Math::is_finite(p_full_angle) || !_are_finite(p_radii) || !_are_finite(p_full_radii), "The angles and radii of a bend must be finite.");
	tube.bend_bone = p_bone;
	tube.bend_angle = p_angle;
	tube.full_angle = p_full_angle;
	tube.bent = p_radii;
	tube.closed = p_full_radii;
	_update_reach(tube);
}

int LimbCollisionSolver3D::get_tube_count() const {
	return tubes.size();
}

void LimbCollisionSolver3D::clear_tubes() {
	tubes.clear();
}

int LimbCollisionSolver3D::add_limb(int p_upper, int p_lower, int p_end, const PackedFloat32Array &p_radii) {
	ERR_FAIL_COND_V(p_upper < 0 || p_lower < 0 || p_end < 0, -1);
	ERR_FAIL_COND_V_MSG(p_radii.size() < 2, -1, "A limb needs at least 2 radii along its lower bone.");
	ERR_FAIL_COND_V_MSG(!_are_finite(p_radii), -1, "The radii of a limb must be finite.");
	Limb limb;
	limb.bones[0] = p_upper;
	limb.bones[1] = p_lower;
	limb.bones[2] = p_end;
	for (const float radius : p_radii) {
		limb.radii.push_back(radius);
	}
	limbs.push_back(limb);
	return limbs.size() - 1;
}

void LimbCollisionSolver3D::add_limb_ball(int p_limb, int p_bone, const Vector3 &p_offset, double p_radius) {
	ERR_FAIL_INDEX(p_limb, (int)limbs.size());
	ERR_FAIL_COND(p_bone < 0);
	ERR_FAIL_COND_MSG(!p_offset.is_finite() || !Math::is_finite(p_radius), "The offset and radius of a ball must be finite.");
	Ball ball;
	ball.bone = p_bone;
	ball.offset = p_offset;
	ball.radius = p_radius;
	limbs[p_limb].balls.push_back(ball);
}

int LimbCollisionSolver3D::get_limb_count() const {
	return limbs.size();
}

void LimbCollisionSolver3D::clear_limbs() {
	limbs.clear();
}

void LimbCollisionSolver3D::set_margin(double p_margin) {
	ERR_FAIL_COND(!Math::is_finite(p_margin));
	margin = p_margin;
}

double LimbCollisionSolver3D::get_margin() const {
	return margin;
}

void LimbCollisionSolver3D::set_return_speed(double p_speed) {
	ERR_FAIL_COND(!Math::is_finite(p_speed));
	return_speed = MAX(p_speed, 0.0);
}

double LimbCollisionSolver3D::get_return_speed() const {
	return return_speed;
}

void LimbCollisionSolver3D::set_max_end_bend(double p_angle) {
	ERR_FAIL_COND(!Math::is_finite(p_angle));
	max_end_bend = CLAMP(p_angle, 0.0, Math::PI);
}

double LimbCollisionSolver3D::get_max_end_bend() const {
	return max_end_bend;
}

void LimbCollisionSolver3D::set_interval(int p_interval) {
	ERR_FAIL_COND(p_interval < 1);
	interval = p_interval;
}

int LimbCollisionSolver3D::get_interval() const {
	return interval;
}

void LimbCollisionSolver3D::solve(Skeleton3D *p_skeleton, double p_delta) {
	ERR_FAIL_NULL(p_skeleton);
	ERR_FAIL_COND(!Math::is_finite(p_delta) || p_delta < 0.0);
	if (tubes.is_empty() || limbs.is_empty() || !_are_bones_valid(p_skeleton)) {
		return;
	}
	const uint64_t id = p_skeleton->get_instance_id();
	if (skeleton_id != id) { // What it remembers is about another one.
		skeleton_id = id;
		reset();
	}

	elapsed += p_delta;
	if (p_delta > 0.0) {
		frame = (frame + 1) % interval;
	}
	if (interval > 1 && (frame > 0 || p_delta == 0.0)) {
		bool ready = true;
		for (const Limb &limb : limbs) {
			ready = ready && limb.has_shown;
		}
		if (ready) {
			for (const Limb &limb : limbs) {
				_pose_limb(p_skeleton, limb, limb.offset, frame % interval);
			}
			return;
		}
	}

	_place_tubes(p_skeleton, elapsed > 0.0);
	for (Limb &limb : limbs) {
		if (_update_limb(p_skeleton, limb, elapsed)) {
			_pose_limb(p_skeleton, limb, limb.offset, 0);
		}
	}
	elapsed = 0.0;
}

void LimbCollisionSolver3D::reset() {
	for (Tube &tube : tubes) {
		tube.placed = false;
	}
	for (Limb &limb : limbs) {
		limb.has_pose = limb.has_goal = limb.has_shown = false; // Without the last, the next frame is not skipped.
	}
	elapsed = 0.0;
}

double LimbCollisionSolver3D::get_limb_depth(Skeleton3D *p_skeleton, int p_limb) const {
	ERR_FAIL_NULL_V(p_skeleton, 0.0);
	ERR_FAIL_INDEX_V(p_limb, (int)limbs.size(), 0.0);
	if (!_are_bones_valid(p_skeleton)) {
		return 0.0;
	}
	const Limb &limb = limbs[p_limb];
	const Vector3 middle = p_skeleton->get_bone_global_pose(limb.bones[1]).origin;
	const Vector3 end = p_skeleton->get_bone_global_pose(limb.bones[2]).origin;
	double deepest = 0.0;
	for (const Tube &tube : tubes) {
		const Transform3D to_local = p_skeleton->get_bone_global_pose(tube.bone).affine_inverse();
		const Bend bend = _get_bend(tube, p_skeleton); // Not the one from the last solve, which was another pose.
		for (uint32_t i = 0; i < limb.radii.size(); i++) {
			deepest = MAX(deepest, _get_depth(tube, bend, to_local.xform(middle.lerp(end, i / (limb.radii.size() - 1.0))), limb.radii[i] + margin));
		}
		for (const Ball &ball : limb.balls) {
			deepest = MAX(deepest, _get_depth(tube, bend, to_local.xform(p_skeleton->get_bone_global_pose(ball.bone).xform(ball.offset)), ball.radius + margin));
		}
	}
	return deepest;
}

void LimbCollisionSolver3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("add_tube", "bone", "low", "high", "columns", "radii", "ends", "round"), &LimbCollisionSolver3D::add_tube, DEFVAL(false), DEFVAL(false));
	ClassDB::bind_method(D_METHOD("set_tube_bend", "tube", "bone", "angle", "radii", "full_angle", "full_radii"), &LimbCollisionSolver3D::set_tube_bend);
	ClassDB::bind_method(D_METHOD("get_tube_count"), &LimbCollisionSolver3D::get_tube_count);
	ClassDB::bind_method(D_METHOD("clear_tubes"), &LimbCollisionSolver3D::clear_tubes);

	ClassDB::bind_method(D_METHOD("add_limb", "upper_bone", "lower_bone", "end_bone", "radii"), &LimbCollisionSolver3D::add_limb);
	ClassDB::bind_method(D_METHOD("add_limb_ball", "limb", "bone", "offset", "radius"), &LimbCollisionSolver3D::add_limb_ball);
	ClassDB::bind_method(D_METHOD("get_limb_count"), &LimbCollisionSolver3D::get_limb_count);
	ClassDB::bind_method(D_METHOD("clear_limbs"), &LimbCollisionSolver3D::clear_limbs);

	ClassDB::bind_method(D_METHOD("set_margin", "margin"), &LimbCollisionSolver3D::set_margin);
	ClassDB::bind_method(D_METHOD("get_margin"), &LimbCollisionSolver3D::get_margin);
	ClassDB::bind_method(D_METHOD("set_return_speed", "speed"), &LimbCollisionSolver3D::set_return_speed);
	ClassDB::bind_method(D_METHOD("get_return_speed"), &LimbCollisionSolver3D::get_return_speed);
	ClassDB::bind_method(D_METHOD("set_max_end_bend", "angle"), &LimbCollisionSolver3D::set_max_end_bend);
	ClassDB::bind_method(D_METHOD("get_max_end_bend"), &LimbCollisionSolver3D::get_max_end_bend);
	ClassDB::bind_method(D_METHOD("set_interval", "frames"), &LimbCollisionSolver3D::set_interval);
	ClassDB::bind_method(D_METHOD("get_interval"), &LimbCollisionSolver3D::get_interval);

	ClassDB::bind_method(D_METHOD("solve", "skeleton", "delta"), &LimbCollisionSolver3D::solve);
	ClassDB::bind_method(D_METHOD("reset"), &LimbCollisionSolver3D::reset);
	ClassDB::bind_method(D_METHOD("get_limb_depth", "skeleton", "limb"), &LimbCollisionSolver3D::get_limb_depth);

	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "margin", PROPERTY_HINT_RANGE, "-0.02,0.05,0.001,or_less,or_greater,suffix:m"), "set_margin", "get_margin");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "return_speed", PROPERTY_HINT_RANGE, "0,10,0.1,or_greater,suffix:m/s"), "set_return_speed", "get_return_speed");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "max_end_bend", PROPERTY_HINT_RANGE, "0,180,0.1,radians_as_degrees"), "set_max_end_bend", "get_max_end_bend");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "interval", PROPERTY_HINT_RANGE, "1,8,1,or_greater"), "set_interval", "get_interval");
}

LimbCollisionSolver3D::LimbCollisionSolver3D() {
	static SafeNumeric<uint32_t> made;
	frame = made.increment() % 5040; // So that not all of them solve in the same frame when they skip some.
}
