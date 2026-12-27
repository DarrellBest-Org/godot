/**************************************************************************/
/*  motion_matcher.cpp                                                    */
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

#include "motion_matcher.h"

#include "core/config/engine.h"
#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "core/os/os.h"
#include "scene/3d/visible_on_screen_notifier_3d.h"

uint32_t MotionMatcher::next_phase = 0;

namespace {

// The rate of a critically damped spring that covers about half of its way in p_halflife seconds.
float spring_rate(float p_halflife) {
	return 2.0f * (float)Math::LN2 / MAX(p_halflife, 1e-4f);
}

// Lets a value and its speed die away on a critically damped spring: x(t) = (x0 + (v0 + y x0) t) e^(-y t).
template <typename T>
void decay(T &r_value, T &r_velocity, float p_rate, float p_falloff, float p_time) {
	const T push = r_velocity + r_value * p_rate;
	r_value = (r_value + push * p_time) * p_falloff;
	r_velocity = (r_velocity - push * (p_rate * p_time)) * p_falloff;
}

Vector3 to_rotation_vector(const Quaternion &p_rotation) {
	const Vector3 axis(p_rotation.x, p_rotation.y, p_rotation.z);
	const float sine = axis.length();
	if (sine < 1e-6f) {
		return axis * (p_rotation.w < 0.0f ? -2.0f : 2.0f);
	}
	// The short way around.
	const float angle = p_rotation.w < 0.0f ? -2.0f * Math::atan2(sine, (float)-p_rotation.w) : 2.0f * Math::atan2(sine, (float)p_rotation.w);
	return axis * (angle / sine);
}

Quaternion from_rotation_vector(const Vector3 &p_vector) {
	const float angle = p_vector.length();
	if (angle < 1e-5f) {
		return Quaternion(p_vector.x * 0.5f, p_vector.y * 0.5f, p_vector.z * 0.5f, 1.0f).normalized();
	}
	const Vector3 axis = p_vector * (Math::sin(angle * 0.5f) / angle);
	return Quaternion(axis.x, axis.y, axis.z, Math::cos(angle * 0.5f));
}

Vector2 ground(const Vector3 &p_vector) {
	return Vector2(p_vector.x, p_vector.z);
}

} // namespace

/* ---- Set up ---- */

MotionMatcher::MotionMatcher() {
	// Spread the searches of many characters evenly over the interval, the same way every run.
	const float phase = Math::fmod(0.618034 * next_phase++, 1.0);
	search_wait = phase * search_interval;
}

void MotionMatcher::_database_changed() {
	// The new data is picked up at the next step.
	if (database.is_null() || database->get_data() != data || (data.is_valid() && !data->tracks_bound)) {
		bound = false;
	}
	update_configuration_warnings();
}

void MotionMatcher::_skeleton_changed(Skeleton3D *p_old, Skeleton3D *p_new) {
	bound = false;
}

bool MotionMatcher::_bind() {
	Skeleton3D *skeleton = get_skeleton();
	if (bound && skeleton && skeleton->get_instance_id() == bound_skeleton && skeleton->get_version() == bound_version) {
		return data.is_valid();
	}
	if (!skeleton) {
		return false;
	}
	bound = true;
	bound_skeleton = skeleton->get_instance_id();
	bound_version = skeleton->get_version();
	data = database.is_valid() ? database->get_runtime_data() : Ref<MotionDatabaseData>();
	driven.clear();
	feet.clear();
	tags_dirty = true;
	bone_to_driven.resize(skeleton->get_bone_count());
	for (int &E : bone_to_driven) {
		E = -1;
	}
	reset();
	if (data.is_null()) {
		return false;
	}

	for (uint32_t s = 0; s < data->bone_names.size(); s++) {
		DrivenBone bone;
		bone.bone = skeleton->find_bone(data->bone_names[s]);
		bone.source = s;
		if (bone.bone < 0) {
			continue;
		}
		for (const MotionDatabaseData::ClipTracks &tracks : data->clip_tracks) {
			bone.has_position = bone.has_position || tracks.position[s] >= 0;
		}
		const Transform3D rest = skeleton->get_bone_rest(bone.bone);
		bone.rest_rotation = rest.basis.get_rotation_quaternion();
		bone.rest_position = rest.origin;
		// A bone without a parent carries the way the character goes, which is taken out of it.
		bone.has_position = bone.has_position || skeleton->get_bone_parent(bone.bone) < 0;
		bone_to_driven[bone.bone] = driven.size();
		driven.push_back(bone);
	}

	for (uint32_t f = 0; f < data->foot_names.size(); f++) {
		Foot foot;
		foot.foot = skeleton->find_bone(data->foot_names[f]);
		foot.toe = data->toe_names[f].is_empty() ? foot.foot : skeleton->find_bone(data->toe_names[f]);
		if (foot.foot >= 0 && foot.toe >= 0) {
			foot.shin = skeleton->get_bone_parent(foot.foot);
			foot.thigh = foot.shin >= 0 ? skeleton->get_bone_parent(foot.shin) : -1;
			if (foot.thigh >= 0 && (bone_to_driven[foot.thigh] < 0 || bone_to_driven[foot.shin] < 0 || bone_to_driven[foot.foot] < 0)) {
				foot.thigh = -1;
			}
			if (foot.thigh >= 0) {
				// People stand at rest with their knees to the front.
				const Basis thigh_rest = skeleton->get_bone_global_rest(foot.thigh).basis.orthonormalized();
				foot.knee_forward = thigh_rest.xform_inv(Vector3(data->forward.x, 0, data->forward.y));
			}
		}
		feet.push_back(foot);
	}

	for (Pose *E : { &pose, &previous_pose, &older_pose, &blend_from, &blend_ahead }) {
		E->rotations.resize(driven.size());
		E->positions.resize(driven.size());
	}
	offsets.resize(driven.size());
	return true;
}

void MotionMatcher::_release_feet() {
	for (Foot &foot : feet) {
		foot.contact = false;
		foot.locked = false;
		foot.offset = Vector3();
		foot.offset_velocity = Vector3();
		foot.lift = 0.0f;
		foot.lift_velocity = 0.0f;
		foot.step_time = -1.0f;
	}
}

void MotionMatcher::reset() {
	playing = Playback();
	leaving = Playback();
	placed = false;
	pose_valid = false;
	velocity_valid = false;
	blending = false;
	pose_delta = 0.0f;
	body_velocity = Vector2();
	body_acceleration = Vector2();
	body_yaw_velocity = 0.0f;
	root_velocity = Vector2();
	root_offset_velocity = Vector2();
	root_yaw_velocity = 0.0f;
	root_offset_yaw_velocity = 0.0f;
	root_motion_position = Vector3();
	root_motion_rotation = Quaternion();
	search_forced = true;
	prediction.clear();
	_release_feet();
}

void MotionMatcher::_update_process() {
	const bool runs = is_active() && !Engine::get_singleton()->is_editor_hint();
	set_process_internal(runs && callback_mode_process == CALLBACK_MODE_PROCESS_IDLE);
	set_physics_process_internal(runs && callback_mode_process == CALLBACK_MODE_PROCESS_PHYSICS);
}

void MotionMatcher::_set_active(bool p_active) {
	_update_process();
	if (!p_active) {
		reset(); // Turned on again, it starts from where the character is then.
	}
}

void MotionMatcher::_notification(int p_what) {
	switch (p_what) {
		case NOTIFICATION_ENTER_TREE: {
			bound = false;
			_update_process();
		} break;
		case NOTIFICATION_INTERNAL_PROCESS: {
			_step(get_process_delta_time());
		} break;
		case NOTIFICATION_INTERNAL_PHYSICS_PROCESS: {
			_step(get_physics_process_delta_time());
		} break;
	}
}

bool MotionMatcher::_is_hidden() const {
	const Skeleton3D *skeleton = get_skeleton();
	if (!skeleton || !skeleton->is_visible_in_tree() || !is_visible_in_tree()) {
		return true;
	}
	if (visibility_notifier.is_empty()) {
		return false;
	}
	const VisibleOnScreenNotifier3D *notifier = Object::cast_to<VisibleOnScreenNotifier3D>(get_node_or_null(visibility_notifier));
	return notifier && !notifier->is_on_screen();
}

Node3D *MotionMatcher::_get_root_node() const {
	if (!root_node.is_empty()) {
		return Object::cast_to<Node3D>(get_node_or_null(root_node));
	}
	Skeleton3D *skeleton = get_skeleton();
	if (!skeleton) {
		return nullptr;
	}
	Node3D *parent = Object::cast_to<Node3D>(skeleton->get_parent());
	return parent ? parent : skeleton;
}

MotionPlanar MotionMatcher::_get_character(const Transform3D &p_skeleton) const {
	const Vector3 forward = p_skeleton.basis.get_column(Vector3::AXIS_Z);
	return { ground(p_skeleton.origin), MotionPlanar::direction_to_yaw(ground(forward)) };
}

/* ---- Where to go ---- */

// With y the rate of the spring, j0 = v0 - goal and j1 = a0 + j0 y:
//   v(t) = goal + (j0 + j1 t) e^(-y t),   a(t) = (a0 - j1 y t) e^(-y t),
// and the integral of v(t) moves the position.
void MotionMatcher::_spring_velocity(Vector2 &r_position, Vector2 &r_velocity, Vector2 &r_acceleration, const Vector2 &p_goal, float p_halflife, float p_time) {
	const float y = spring_rate(p_halflife);
	const float falloff = Math::exp(-y * p_time);
	const Vector2 j0 = r_velocity - p_goal;
	const Vector2 j1 = r_acceleration + j0 * y;
	r_position += p_goal * p_time + (j0 + j1 / y - (j0 + j1 * (p_time + 1.0f / y)) * falloff) / y;
	r_velocity = p_goal + (j0 + j1 * p_time) * falloff;
	r_acceleration = (r_acceleration - j1 * (y * p_time)) * falloff;
}

void MotionMatcher::_spring_angle(float &r_angle, float &r_velocity, float p_goal, float p_halflife, float p_time) {
	const float y = spring_rate(p_halflife);
	float offset = MotionPlanar::wrap(r_angle - p_goal);
	decay(offset, r_velocity, y, (float)Math::exp(-y * p_time), p_time);
	r_angle = MotionPlanar::wrap(p_goal + offset);
}

float MotionMatcher::_get_yaw_goal(float p_yaw) const {
	Vector2 direction = ground(desired_facing);
	if (direction.is_zero_approx()) {
		direction = ground(desired_velocity);
		if (direction.length_squared() < 0.01f) {
			return p_yaw;
		}
	}
	return MotionPlanar::wrap(MotionPlanar::direction_to_yaw(direction) - MotionPlanar::direction_to_yaw(data->forward));
}

MotionPlanar MotionMatcher::_predict_at(float p_time) const {
	MotionPlanar at = body;
	Vector2 velocity = body_velocity;
	Vector2 acceleration = body_acceleration;
	float yaw_velocity = body_yaw_velocity;
	_spring_velocity(at.position, velocity, acceleration, ground(desired_velocity), velocity_halflife, p_time);
	_spring_angle(at.yaw, yaw_velocity, _get_yaw_goal(body.yaw), facing_halflife, p_time);
	return at;
}

void MotionMatcher::_predict() {
	prediction.resize(data->times.size());
	for (uint32_t i = 0; i < prediction.size(); i++) {
		prediction[i] = _predict_at(data->times[i]);
	}
}

/* ---- Search ---- */

void MotionMatcher::_search(const MotionPlanar &p_character, float p_scale) {
	if (tags_dirty) {
		bool ignored;
		required_mask = data->get_tag_mask(required_tags, tags_impossible);
		excluded_mask = data->get_tag_mask(excluded_tags, ignored);
		tags_dirty = false;
		if (tags_impossible) {
			WARN_PRINT(vformat("%s: a required tag is on none of the database's animations, so no pose fits.", get_name()));
		}
	}
	if (tags_impossible) {
		return;
	}

	const uint64_t begin = OS::get_singleton()->get_ticks_usec();
	float query[MotionDatabaseData::MAX_STRIDE] = {};
	const float forward_yaw = MotionPlanar::direction_to_yaw(data->forward);
	for (uint32_t t = 0; t < prediction.size(); t++) {
		const MotionPlanar ahead = p_character.relative(prediction[t]);
		const Vector2 direction = MotionPlanar::yaw_to_direction(ahead.yaw + forward_yaw);
		const int position_at = data->trajectory_position_offset(t);
		const int direction_at = data->trajectory_direction_offset(t);
		query[position_at] = data->normalize(position_at, ahead.position.x / p_scale);
		query[position_at + 1] = data->normalize(position_at + 1, ahead.position.y / p_scale);
		query[direction_at] = data->normalize(direction_at, direction.x);
		query[direction_at + 1] = data->normalize(direction_at + 1, direction.y);
	}

	// The body is the frame that plays now, so staying costs no more than what its path misses.
	const int pose_at = data->foot_position_offset(0);
	int current = -1;
	float limit = FLT_MAX;
	if (playing.clip >= 0) {
		const MotionDatabaseData::Clip &clip = data->clips[playing.clip];
		current = data->time_to_row(clip, playing.time);
		memcpy(query + pose_at, data->get_row(current) + pose_at, (data->stride - pose_at) * sizeof(float));
		const bool ended = !clip.loop && playing.time >= clip.length;
		if (!ended && (clip.tags & required_mask) == required_mask && !(clip.tags & excluded_mask)) {
			limit = MotionDatabaseData::row_cost(query, data->get_row(current), data->stride) * (1.0f - continuing_bias);
		}
	} else {
		// Nothing played yet: a body that stands still, with its feet in the most usual place.
		for (int d = data->foot_velocity_offset(0); d < data->dimensions; d++) {
			query[d] = data->normalize(d, 0.0f);
		}
	}

	const MotionDatabaseData::SearchResult found = data->search(query, required_mask, excluded_mask, limit, scratch);
	last_search_usec = OS::get_singleton()->get_ticks_usec() - begin;
	search_count++;
	if (found.row < 0) {
		return;
	}
	last_search_cost = found.cost;
	if (current >= 0 && limit != FLT_MAX && data->row_clips[found.row] == playing.clip) {
		// A jump of a few frames within the clip is not worth a blend.
		const MotionDatabaseData::Clip &clip = data->clips[playing.clip];
		int apart = Math::abs(found.row - current);
		if (clip.loop) {
			apart = MIN(apart, clip.row_count - apart);
		}
		if (apart * clip.step < 0.15f) {
			return;
		}
	}
	_play(found.row);
}

void MotionMatcher::_play(int p_row) {
	const int index = data->row_clips[p_row];
	const MotionDatabaseData::Clip &clip = data->clips[index];
	if (playing.clip >= 0 && leaving.clip < 0) {
		leaving = playing;
	}
	const bool started = playing.clip < 0;
	const bool other = playing.clip != index;
	playing.clip = index;
	playing.time = (p_row - clip.first_row) * clip.step;

	if (!started) {
		const MotionPlanar now = data->sample_root(clip, playing.time);
		const MotionPlanar next = data->sample_root(clip, playing.time + clip.step);
		const MotionPlanar ahead = now.relative(next);
		root_offset_velocity = root_velocity - ahead.position / clip.step;
		root_offset_yaw_velocity = root_yaw_velocity - ahead.yaw / clip.step;
	}
	if (other) {
		emit_signal(SNAME("animation_changed"), clip.name, playing.time);
	}
}

/* ---- One step ---- */

void MotionMatcher::advance(double p_delta) {
	ERR_FAIL_COND_MSG(!is_inside_tree(), "A MotionMatcher works only inside the scene tree.");
	if (is_active()) {
		_step(p_delta);
	}
}

void MotionMatcher::_step(double p_delta) {
	root_motion_position = Vector3();
	root_motion_rotation = Quaternion();
	if (p_delta <= 0.0 || (hidden_mode == HIDDEN_MODE_STOP && _is_hidden()) || !_bind()) {
		return;
	}
	const float delta = p_delta;
	const Transform3D skeleton_transform = get_skeleton()->get_global_transform();
	const float scale = MAX(skeleton_transform.basis.get_column(Vector3::AXIS_Y).length(), 1e-4f);
	MotionPlanar character = _get_character(skeleton_transform);

	// Anything else that moved the character since (a wall, a teleport, the game) moves the body along.
	if (!placed) {
		body = character;
		placed = true;
	} else {
		const Vector2 moved = character.position - expected.position;
		if (moved.length() > 0.5f * scale) { // A teleport: the feet come along instead of reaching back.
			_release_feet();
		}
		body.position += moved;
		body.yaw = MotionPlanar::wrap(body.yaw + character.yaw - expected.yaw);
	}

	const MotionPlanar body_before = body;
	_spring_velocity(body.position, body_velocity, body_acceleration, ground(desired_velocity), velocity_halflife, delta);
	_spring_angle(body.yaw, body_yaw_velocity, _get_yaw_goal(body.yaw), facing_halflife, delta);
	const float body_speed = body_before.position.distance_to(body.position) / delta / scale;

	// Move on in the clip, and with it.
	const MotionPlanar before = character;
	bool ended = false;
	if (playing.clip >= 0) {
		const MotionDatabaseData::Clip &clip = data->clips[playing.clip];
		const MotionPlanar from = data->sample_root(clip, playing.time);
		float rate = 1.0f;
		if (playback_warp > 0.0f) {
			const float ahead = MAX(delta, 0.1f);
			const float clip_speed = from.relative(data->sample_root(clip, playing.time + ahead)).position.length() / ahead;
			if (clip_speed > 0.3f && body_speed > 0.3f) {
				rate = CLAMP(body_speed / clip_speed, 1.0f - playback_warp, 1.0f + playback_warp);
			}
		}
		playing.time += delta * rate;
		MotionPlanar moved = from.relative(data->sample_root(clip, playing.time));
		if (clip.loop) {
			playing.time = Math::fposmod(playing.time, clip.length);
		} else if (playing.time >= clip.length) {
			playing.time = clip.length;
			ended = true;
		}
		// The speed of the old clip dies away instead of stopping dead, as the pose does.
		const float falloff = Math::exp(-spring_rate(blend_halflife) * delta);
		moved.position += root_offset_velocity * (delta * falloff);
		root_offset_velocity *= falloff;
		moved.yaw += root_offset_yaw_velocity * (delta * falloff);
		root_offset_yaw_velocity *= falloff;
		root_velocity = moved.position / delta;
		root_yaw_velocity = moved.yaw / delta;
		moved.position *= scale;
		character = character.compose(moved);
	}

	// Pull the character softly after the body, and never let it fall behind by more than allowed.
	const float pull = 1.0f - Math::exp(-(float)Math::LN2 * delta / MAX(drift_halflife, 1e-4f));
	Vector2 drift = body.position - character.position;
	character.position += drift * pull;
	drift = body.position - character.position;
	character.position = body.position - drift.limit_length(maximum_drift * scale);
	float drift_angle = MotionPlanar::wrap(body.yaw - character.yaw) * (1.0f - pull);
	drift_angle = CLAMP(drift_angle, -maximum_drift_angle, maximum_drift_angle);
	character.yaw = MotionPlanar::wrap(body.yaw - drift_angle);

	_predict();

	// Search at every interval, and at once when the player changes their mind or the clip is over.
	search_wait -= delta;
	search_age += delta;
	const Vector2 wanted = ground(desired_velocity);
	const Vector2 facing = ground(desired_facing).normalized();
	if (search_age >= search_interval * 0.3f && (wanted.distance_to(searched_velocity) > 0.5f * scale || facing.distance_to(searched_facing) > 0.5f)) {
		search_forced = true;
	}
	if (search_wait <= 0.0f || search_forced || ended || playing.clip < 0) {
		// Keep to the character's own turn in the interval, whatever forced this search.
		while (search_wait <= 0.0f) {
			search_wait += MAX(search_interval, 0.001f);
			if (search_wait <= -1.0f) {
				search_wait = 0.001f;
			}
		}
		search_forced = false;
		search_age = 0.0f;
		searched_velocity = wanted;
		searched_facing = facing;
		_search(character, scale);
	}

	const MotionPlanar step = before.relative(character);
	root_motion_position = Vector3(step.position.x, 0, step.position.y);
	root_motion_rotation = Quaternion(Vector3(0, 1, 0), step.yaw);
	expected = character;
	pose_delta += delta;

	if (apply_root_motion) {
		Node3D *root = _get_root_node();
		if (root) {
			Transform3D transform = root->get_global_transform();
			const Vector3 pivot(before.position.x, transform.origin.y, before.position.y);
			const Vector3 target(character.position.x, transform.origin.y, character.position.y);
			const Basis turn(Vector3(0, 1, 0), step.yaw);
			transform.origin = target + turn.xform(transform.origin - pivot);
			const Vector3 size = transform.basis.get_scale();
			transform.basis = (turn * transform.basis).orthonormalized().scaled_local(size);
			root->set_global_transform(transform);
		}
	}
	emit_signal(SNAME("advanced"));
}

/* ---- Pose ---- */

void MotionMatcher::_sample(const Playback &p_playback, Pose &r_pose) const {
	const MotionDatabaseData::Clip &clip = data->clips[p_playback.clip];
	const MotionDatabaseData::ClipTracks &tracks = data->clip_tracks[p_playback.clip];
	const Animation *animation = tracks.animation.ptr();
	const float motion_scale = get_skeleton()->get_motion_scale();
	const double time = p_playback.time;
	for (uint32_t i = 0; i < driven.size(); i++) {
		const DrivenBone &bone = driven[i];
		Quaternion &rotation = r_pose.rotations[i];
		if (tracks.rotation[bone.source] < 0 || animation->try_rotation_track_interpolate(tracks.rotation[bone.source], time, &rotation) != OK) {
			rotation = bone.rest_rotation;
		}
		if (bone.has_position) {
			Vector3 &position = r_pose.positions[i];
			if (tracks.position[bone.source] >= 0 && animation->try_position_track_interpolate(tracks.position[bone.source], time, &position) == OK) {
				position *= motion_scale;
			} else {
				position = bone.rest_position;
			}
		}
	}

	// The way the character went is the root node's now, not the skeleton's.
	const MotionPlanar root = data->sample_root(clip, p_playback.time);
	const Quaternion turn_back(Vector3(0, 1, 0), -root.yaw);
	const Skeleton3D *skeleton = get_skeleton();
	for (uint32_t i = 0; i < driven.size(); i++) {
		if (skeleton->get_bone_parent(driven[i].bone) < 0) {
			r_pose.rotations[i] = turn_back * r_pose.rotations[i];
			r_pose.positions[i] = turn_back.xform(r_pose.positions[i] - Vector3(root.position.x, 0, root.position.y));
		}
	}
}

// The old clip's pose goes on from where it was, and the new one starts with the whole difference between them in
// both place and speed. That difference then dies away, so nothing jumps and only one clip needs sampling.
void MotionMatcher::_start_blend() {
	_sample(leaving, blend_from);
	const float step = data->clips[playing.clip].step;
	Playback ahead = playing;
	ahead.time += step;
	const MotionDatabaseData::Clip &clip = data->clips[playing.clip];
	float ahead_step = step;
	if (clip.loop) {
		ahead.time = Math::fposmod(ahead.time, clip.length);
	} else {
		ahead.time = MIN(ahead.time, clip.length);
		ahead_step = MAX(ahead.time - playing.time, 0.0f);
	}
	const bool has_speed = velocity_valid && previous_pose_delta > 0.0f;
	if (has_speed && ahead_step > 1e-4f) {
		_sample(ahead, blend_ahead);
	}
	const float per_second = has_speed ? 1.0f / previous_pose_delta : 0.0f;
	for (uint32_t i = 0; i < driven.size(); i++) {
		BoneOffset &offset = offsets[i];
		Quaternion old_rotation = blend_from.rotations[i];
		if (blending) {
			old_rotation = from_rotation_vector(offset.rotation) * old_rotation;
		}
		offset.rotation = to_rotation_vector(old_rotation * pose.rotations[i].inverse());
		offset.rotation_velocity = Vector3();
		if (has_speed) {
			offset.rotation_velocity = to_rotation_vector(previous_pose.rotations[i] * older_pose.rotations[i].inverse()) * per_second;
			if (ahead_step > 1e-4f) {
				offset.rotation_velocity -= to_rotation_vector(blend_ahead.rotations[i] * pose.rotations[i].inverse()) / ahead_step;
			}
		}
		if (driven[i].has_position) {
			const Vector3 old_position = blend_from.positions[i] + (blending ? offset.position : Vector3());
			offset.position = old_position - pose.positions[i];
			offset.position_velocity = Vector3();
			if (has_speed) {
				offset.position_velocity = (previous_pose.positions[i] - older_pose.positions[i]) * per_second;
				if (ahead_step > 1e-4f) {
					offset.position_velocity -= (blend_ahead.positions[i] - pose.positions[i]) / ahead_step;
				}
			}
		}
	}
	blending = true;
	blend_age = 0.0f;
}

void MotionMatcher::_blend(float p_delta) {
	const float rate = spring_rate(blend_halflife);
	const float falloff = Math::exp(-rate * p_delta);
	for (uint32_t i = 0; i < driven.size(); i++) {
		BoneOffset &offset = offsets[i];
		decay(offset.rotation, offset.rotation_velocity, rate, falloff, p_delta);
		if (driven[i].has_position) {
			decay(offset.position, offset.position_velocity, rate, falloff, p_delta);
		}
	}
	blend_age += p_delta;
	if (blend_age > blend_halflife * 10.0f) {
		blending = false; // Less than a hundredth of a percent is left.
	}
}

void MotionMatcher::_process_modification(double p_delta) {
	if (Engine::get_singleton()->is_editor_hint() || (hidden_mode != HIDDEN_MODE_FULL && _is_hidden())) {
		velocity_valid = false;
		pose_valid = false;
		return;
	}
	Skeleton3D *skeleton = get_skeleton();
	if (!skeleton || !bound || data.is_null() || playing.clip < 0 || skeleton->get_version() != bound_version) {
		return;
	}
	const float delta = pose_delta;
	pose_delta = 0.0f;
	if (delta > 0.0f || !pose_valid) {
		_sample(playing, pose);
		if (!pose_valid) {
			blending = false; // Shown again after a pause: there is nothing to blend from.
			_release_feet();
		} else {
			if (blending) {
				_blend(delta);
			}
			if (leaving.clip >= 0) {
				_start_blend();
			}
		}
		leaving = Playback();
		if (blending) {
			for (uint32_t i = 0; i < driven.size(); i++) {
				pose.rotations[i] = from_rotation_vector(offsets[i].rotation) * pose.rotations[i];
				if (driven[i].has_position) {
					pose.positions[i] += offsets[i].position;
				}
			}
		}
		SWAP(older_pose, previous_pose);
		for (uint32_t i = 0; i < driven.size(); i++) {
			previous_pose.rotations[i] = pose.rotations[i];
			previous_pose.positions[i] = pose.positions[i];
		}
		pose_was_shown = pose_valid;
		velocity_valid = pose_valid;
		pose_valid = true;
		previous_pose_delta = delta;
		_lock_feet(skeleton, delta);
	}
	for (uint32_t i = 0; i < driven.size(); i++) {
		skeleton->set_bone_pose_rotation(driven[i].bone, pose.rotations[i]);
		if (driven[i].has_position) {
			skeleton->set_bone_pose_position(driven[i].bone, pose.positions[i]);
		}
	}
}

/* ---- Foot lock ---- */

Transform3D MotionMatcher::_get_global(const Skeleton3D *p_skeleton, int p_bone) const {
	Transform3D global;
	for (int bone = p_bone; bone >= 0; bone = p_skeleton->get_bone_parent(bone)) {
		const int index = bone_to_driven[bone];
		Transform3D local;
		if (index < 0) {
			local = p_skeleton->get_bone_pose(bone);
		} else {
			local.basis = Basis(pose.rotations[index]);
			local.origin = driven[index].has_position ? pose.positions[index] : p_skeleton->get_bone_pose_position(bone);
		}
		global = local * global;
	}
	return global;
}

void MotionMatcher::_set_global_rotation(const Skeleton3D *p_skeleton, int p_bone, const Basis &p_rotation) {
	const int parent = p_skeleton->get_bone_parent(p_bone);
	const Basis parent_basis = parent < 0 ? Basis() : _get_global(p_skeleton, parent).basis.orthonormalized();
	pose.rotations[bone_to_driven[p_bone]] = (parent_basis.inverse() * p_rotation).get_rotation_quaternion();
}

void MotionMatcher::_lock_feet(const Skeleton3D *p_skeleton, float p_delta) {
	const uint8_t contacts = data->contacts[data->time_to_row(data->clips[playing.clip], playing.time)];
	const Transform3D to_world = p_skeleton->get_global_transform();
	const Basis from_world = to_world.basis.inverse();
	const float scale = MAX(to_world.basis.get_column(Vector3::AXIS_Y).length(), 1e-4f);
	const float reach = foot_unlock_distance * scale;
	const float rate = spring_rate(foot_unlock_halflife);
	const float falloff = Math::exp(-rate * p_delta);

	const Transform3D body_step = pose_was_shown ? to_world * previous_skeleton.affine_inverse() : Transform3D();
	previous_skeleton = to_world;

	for (uint32_t f = 0; f < feet.size(); f++) {
		Foot &foot = feet[f];
		const bool contact = contacts & (1 << f);
		if (foot.thigh < 0) {
			foot.contact = contact;
			continue;
		}
		const Transform3D foot_global = _get_global(p_skeleton, foot.foot);
		const Vector3 toe = foot.toe == foot.foot ? foot_global.origin : _get_global(p_skeleton, foot.toe).origin;
		const Vector3 toe_world = to_world.xform(toe);

		const Vector3 offset_before = foot.offset;
		float step_lift = 0.0f;
		decay(foot.lift, foot.lift_velocity, rate, falloff, p_delta);
		if (!foot_lock) {
			foot.locked = false;
			foot.offset = Vector3();
			foot.offset_velocity = Vector3();
			foot.lift = 0.0f;
			foot.lift_velocity = 0.0f;
			foot.step_time = -1.0f;
		} else if (foot.step_time >= 0.0f) {
			// A corrective step: up from where the foot stood, and down to where the animated foot will be by then.
			const auto get_lift = [&](float p_progress) {
				const float up = CLAMP(MIN(p_progress, 1.0f - p_progress) * 4.0f, 0.0f, 1.0f);
				return foot_step_height * scale * up * up * (3.0f - 2.0f * up);
			};
			const float lift_before = get_lift(MIN(foot.step_time / foot_step_duration, 1.0f));
			foot.step_time += p_delta;
			const float progress = MIN(foot.step_time / foot_step_duration, 1.0f);
			if (progress < 0.7f || p_delta <= 0.0f) { // After that the foot comes down where it was going to.
				foot.step_to = toe_world;
				if (p_delta > 0.0f) {
					foot.step_to += (body_step.xform(toe_world) - toe_world) * (foot_step_duration * (1.0f - progress) / p_delta);
				}
			}
			// Straight up first and straight down last, so that nothing drags over the ground.
			const float across = CLAMP((progress - 0.1f) / 0.8f, 0.0f, 1.0f);
			const float eased = across * across * (3.0f - 2.0f * across);
			foot.offset = foot.step_from.lerp(foot.step_to, eased) - toe_world;
			foot.offset.y = 0.0f;
			step_lift = get_lift(progress);
			if (p_delta > 0.0f) {
				foot.offset_velocity = (foot.offset - offset_before) / p_delta;
			}
			if (progress >= 1.0f || !contact) {
				foot.step_time = -1.0f; // Down, or the clip lifts the foot itself now.
				foot.lift += step_lift; // What is left of the step dies away.
				if (p_delta > 0.0f) {
					foot.lift_velocity += (step_lift - lift_before) / p_delta;
				}
				step_lift = 0.0f;
			}
		} else if (!foot.locked) {
			decay(foot.offset, foot.offset_velocity, rate, falloff, p_delta);
		}
		if (foot_lock && !foot.locked && contact && foot.step_time < 0.0f) {
			foot.locked = true; // Plant the foot where it is now.
			foot.lock_position = toe_world + foot.offset;
		}
		if (foot.locked) {
			foot.offset = foot.lock_position - toe_world;
			foot.offset.y = 0.0f; // The ground can rise and fall under a character that walks on.
			if (p_delta > 0.0f) {
				foot.offset_velocity = (foot.offset - offset_before) / p_delta; // What it is let go with.
			}
			if (!contact) {
				foot.locked = false;
			} else {
				// The body left the foot too far behind: step after it, one foot at a time when that is possible.
				bool other_steps = false;
				for (const Foot &other : feet) {
					other_steps = other_steps || other.step_time >= 0.0f;
				}
				const float stretch = foot.offset.length() / MAX(reach, 1e-4f);
				const Vector3 hip = _get_global(p_skeleton, foot.thigh).origin;
				const Vector3 knee = _get_global(p_skeleton, foot.shin).origin;
				const Vector3 ankle = foot_global.origin + from_world.xform(foot.offset + Vector3(0, foot.lift + step_lift, 0));
				const float leg = hip.distance_to(knee) + knee.distance_to(foot_global.origin);
				const float missing = hip.distance_to(ankle) - leg * 1.01f;
				if (stretch > (other_steps ? 1.5f : 1.0f) || missing > 0.0f) {
					foot.locked = false;
					foot.step_time = 0.0f;
					foot.step_from = foot.lock_position;
				}
			}
		}
		foot.contact = contact && foot.step_time < 0.0f;
		// Two-bone IK: the leg reaches for the moved ankle, and the knee stays on the side the animation has it on.
		// A blend can carry a stretched knee past straight; that, too, is put right here.
		const Transform3D thigh = _get_global(p_skeleton, foot.thigh);
		const Transform3D shin = _get_global(p_skeleton, foot.shin);
		const Vector3 hip = thigh.origin;
		const Vector3 target = foot_global.origin + from_world.xform(foot.offset + Vector3(0, foot.lift + step_lift, 0));
		const float upper = hip.distance_to(shin.origin);
		const float lower = shin.origin.distance_to(foot_global.origin);
		Vector3 new_direction = target - hip;
		if (upper < 1e-4f || lower < 1e-4f || new_direction.length() < 1e-4f || hip.distance_to(foot_global.origin) < 1e-4f) {
			continue;
		}
		// A knee snaps when its leg gets dead straight, so the last 2% of the reach are given out ever more sparingly,
		// unless the animation has the leg that straight itself.
		const float full = (upper + lower) * 0.9995f;
		const float soft = CLAMP(hip.distance_to(foot_global.origin), (upper + lower) * 0.98f, full);
		float distance = MAX(new_direction.length(), Math::abs(upper - lower) + 1e-4f);
		if (distance > soft) {
			distance = full - (full - soft) * Math::exp(-(distance - soft) / MAX(full - soft, 1e-5f));
		}
		new_direction.normalize();
		const Quaternion swing((foot_global.origin - hip).normalized(), new_direction);
		Vector3 bend = swing.xform(shin.origin - hip);
		bend -= new_direction * bend.dot(new_direction);
		Vector3 front = swing.xform(thigh.basis.orthonormalized().xform(foot.knee_forward));
		front -= new_direction * front.dot(new_direction);
		if (front.length_squared() < 1e-6f) {
			continue;
		}
		front.normalize();
		const float in_front = bend.dot(front);
		const float least = (upper + lower) * 0.03f;
		if (in_front < least) {
			bend += front * (least - in_front);
		} else if (foot.offset.length_squared() + foot.lift * foot.lift < 1e-10f * scale * scale && step_lift == 0.0f) {
			continue; // Nothing to do.
		}
		bend.normalize();
		const float along = (upper * upper + distance * distance - lower * lower) / (2.0f * distance);
		const float across = Math::sqrt(MAX(upper * upper - along * along, 0.0f));
		const Vector3 knee = hip + new_direction * along + bend * across;
		const Vector3 ankle = hip + new_direction * distance;

		const Basis foot_rotation = foot_global.basis.orthonormalized();
		const Quaternion turn_upper((shin.origin - hip).normalized(), (knee - hip).normalized());
		_set_global_rotation(p_skeleton, foot.thigh, Basis(turn_upper) * thigh.basis.orthonormalized());
		const Transform3D new_shin = _get_global(p_skeleton, foot.shin);
		const Vector3 new_foot = _get_global(p_skeleton, foot.foot).origin;
		const Quaternion turn_lower((new_foot - new_shin.origin).normalized(), (ankle - new_shin.origin).normalized());
		_set_global_rotation(p_skeleton, foot.shin, Basis(turn_lower) * new_shin.basis.orthonormalized());
		_set_global_rotation(p_skeleton, foot.foot, foot_rotation);
	}
}

/* ---- Properties ---- */

void MotionMatcher::set_database(const Ref<MotionDatabase> &p_database) {
	if (database == p_database) {
		return;
	}
	const Callable changed = callable_mp(this, &MotionMatcher::_database_changed);
	if (database.is_valid()) {
		database->disconnect_changed(changed);
	}
	database = p_database;
	if (database.is_valid()) {
		database->connect_changed(changed);
	}
	bound = false;
	update_configuration_warnings();
}

void MotionMatcher::set_root_node(const NodePath &p_path) {
	root_node = p_path;
}

void MotionMatcher::set_callback_mode_process(CallbackModeProcess p_mode) {
	callback_mode_process = p_mode;
	_update_process();
}

void MotionMatcher::set_desired_velocity(const Vector3 &p_velocity) {
	ERR_FAIL_COND(!p_velocity.is_finite());
	desired_velocity = p_velocity;
}

void MotionMatcher::set_desired_facing(const Vector3 &p_direction) {
	ERR_FAIL_COND(!p_direction.is_finite());
	desired_facing = p_direction;
}

void MotionMatcher::set_required_tags(const PackedStringArray &p_tags) {
	if (required_tags != p_tags) {
		required_tags = p_tags;
		tags_dirty = true;
		search_forced = true;
	}
}

void MotionMatcher::set_excluded_tags(const PackedStringArray &p_tags) {
	if (excluded_tags != p_tags) {
		excluded_tags = p_tags;
		tags_dirty = true;
		search_forced = true;
	}
}

void MotionMatcher::set_search_interval(float p_seconds) {
	const float phase = search_interval > 0.0f ? search_wait / search_interval : 0.0f;
	search_interval = CLAMP(p_seconds, 0.0f, 10.0f);
	search_wait = phase * search_interval;
}

void MotionMatcher::set_continuing_bias(float p_bias) {
	continuing_bias = CLAMP(p_bias, 0.0f, 1.0f);
}

void MotionMatcher::set_blend_halflife(float p_seconds) {
	blend_halflife = CLAMP(p_seconds, 0.001f, 2.0f);
}

void MotionMatcher::set_velocity_halflife(float p_seconds) {
	velocity_halflife = CLAMP(p_seconds, 0.01f, 10.0f);
}

void MotionMatcher::set_facing_halflife(float p_seconds) {
	facing_halflife = CLAMP(p_seconds, 0.01f, 10.0f);
}

void MotionMatcher::set_drift_halflife(float p_seconds) {
	drift_halflife = CLAMP(p_seconds, 0.001f, 10.0f);
}

void MotionMatcher::set_maximum_drift(float p_distance) {
	maximum_drift = MAX(p_distance, 0.0f);
}

void MotionMatcher::set_maximum_drift_angle(float p_angle) {
	maximum_drift_angle = CLAMP(p_angle, 0.0f, (float)Math::PI);
}

void MotionMatcher::set_playback_warp(float p_warp) {
	playback_warp = CLAMP(p_warp, 0.0f, 0.9f);
}

void MotionMatcher::set_foot_lock(bool p_enabled) {
	foot_lock = p_enabled;
}

void MotionMatcher::set_foot_unlock_distance(float p_distance) {
	foot_unlock_distance = MAX(p_distance, 0.0f);
}

void MotionMatcher::set_foot_unlock_halflife(float p_seconds) {
	foot_unlock_halflife = CLAMP(p_seconds, 0.001f, 2.0f);
}

void MotionMatcher::set_foot_step_duration(float p_seconds) {
	foot_step_duration = CLAMP(p_seconds, 0.05f, 2.0f);
}

void MotionMatcher::set_foot_step_height(float p_height) {
	foot_step_height = MAX(p_height, 0.0f);
}

Vector3 MotionMatcher::get_velocity() const {
	return Vector3(body_velocity.x, 0, body_velocity.y);
}

Transform3D MotionMatcher::predict(float p_seconds) const {
	const Skeleton3D *skeleton = get_skeleton();
	ERR_FAIL_COND_V_MSG(!skeleton || !skeleton->is_inside_tree(), Transform3D(), "A MotionMatcher can only predict inside the scene tree.");
	if (data.is_null() || !placed) {
		return skeleton->get_global_transform();
	}
	Transform3D result = _predict_at(MAX(p_seconds, 0.0f)).to_transform();
	result.origin.y = skeleton->get_global_position().y;
	return result;
}

PackedVector3Array MotionMatcher::get_predicted_positions() const {
	PackedVector3Array result;
	const Skeleton3D *skeleton = get_skeleton();
	const float height = skeleton && skeleton->is_inside_tree() ? skeleton->get_global_position().y : 0.0f;
	for (const MotionPlanar &E : prediction) {
		result.push_back(Vector3(E.position.x, height, E.position.y));
	}
	return result;
}

PackedVector3Array MotionMatcher::get_predicted_directions() const {
	PackedVector3Array result;
	if (data.is_valid()) {
		for (const MotionPlanar &E : prediction) {
			const Vector2 direction = E.rotate(data->forward);
			result.push_back(Vector3(direction.x, 0, direction.y));
		}
	}
	return result;
}

StringName MotionMatcher::get_current_animation() const {
	return playing.clip >= 0 ? data->clips[playing.clip].name : StringName();
}

float MotionMatcher::get_current_time() const {
	return playing.time;
}

int MotionMatcher::get_current_frame() const {
	return playing.clip >= 0 ? data->time_to_row(data->clips[playing.clip], playing.time) : -1;
}

bool MotionMatcher::has_foot_contact(int p_foot) const {
	return p_foot >= 0 && p_foot < (int)feet.size() && feet[p_foot].contact;
}

bool MotionMatcher::is_foot_locked(int p_foot) const {
	return p_foot >= 0 && p_foot < (int)feet.size() && feet[p_foot].locked;
}

PackedStringArray MotionMatcher::get_configuration_warnings() const {
	PackedStringArray warnings = SkeletonModifier3D::get_configuration_warnings();
	if (database.is_null()) {
		warnings.push_back(RTR("Set a MotionDatabase for the character to move with."));
	} else if (!database->is_built()) {
		warnings.push_back(RTR("The MotionDatabase is empty. Call its build() method with this skeleton, and save it."));
	}
	return warnings;
}

void MotionMatcher::_bind_methods() {
	ClassDB::bind_method(D_METHOD("advance", "delta"), &MotionMatcher::advance);
	ClassDB::bind_method(D_METHOD("reset"), &MotionMatcher::reset);
	ClassDB::bind_method(D_METHOD("get_root_motion_position"), &MotionMatcher::get_root_motion_position);
	ClassDB::bind_method(D_METHOD("get_root_motion_rotation"), &MotionMatcher::get_root_motion_rotation);
	ClassDB::bind_method(D_METHOD("get_velocity"), &MotionMatcher::get_velocity);
	ClassDB::bind_method(D_METHOD("predict", "seconds"), &MotionMatcher::predict);
	ClassDB::bind_method(D_METHOD("get_predicted_positions"), &MotionMatcher::get_predicted_positions);
	ClassDB::bind_method(D_METHOD("get_predicted_directions"), &MotionMatcher::get_predicted_directions);
	ClassDB::bind_method(D_METHOD("get_current_animation"), &MotionMatcher::get_current_animation);
	ClassDB::bind_method(D_METHOD("get_current_time"), &MotionMatcher::get_current_time);
	ClassDB::bind_method(D_METHOD("get_current_frame"), &MotionMatcher::get_current_frame);
	ClassDB::bind_method(D_METHOD("has_foot_contact", "foot"), &MotionMatcher::has_foot_contact);
	ClassDB::bind_method(D_METHOD("is_foot_locked", "foot"), &MotionMatcher::is_foot_locked);
	ClassDB::bind_method(D_METHOD("get_search_count"), &MotionMatcher::get_search_count);
	ClassDB::bind_method(D_METHOD("get_last_search_usec"), &MotionMatcher::get_last_search_usec);
	ClassDB::bind_method(D_METHOD("get_last_search_cost"), &MotionMatcher::get_last_search_cost);

#define MATCHER_BIND(m_name, m_getter, m_argument) \
	ClassDB::bind_method(D_METHOD("set_" #m_name, m_argument), &MotionMatcher::set_##m_name); \
	ClassDB::bind_method(D_METHOD(#m_getter), &MotionMatcher::m_getter);

	MATCHER_BIND(database, get_database, "database")
	MATCHER_BIND(root_node, get_root_node, "path")
	MATCHER_BIND(apply_root_motion, is_applying_root_motion, "apply")
	MATCHER_BIND(callback_mode_process, get_callback_mode_process, "mode")
	MATCHER_BIND(hidden_mode, get_hidden_mode, "mode")
	MATCHER_BIND(visibility_notifier, get_visibility_notifier, "path")
	MATCHER_BIND(desired_velocity, get_desired_velocity, "velocity")
	MATCHER_BIND(desired_facing, get_desired_facing, "direction")
	MATCHER_BIND(required_tags, get_required_tags, "tags")
	MATCHER_BIND(excluded_tags, get_excluded_tags, "tags")
	MATCHER_BIND(search_interval, get_search_interval, "seconds")
	MATCHER_BIND(continuing_bias, get_continuing_bias, "bias")
	MATCHER_BIND(blend_halflife, get_blend_halflife, "seconds")
	MATCHER_BIND(velocity_halflife, get_velocity_halflife, "seconds")
	MATCHER_BIND(facing_halflife, get_facing_halflife, "seconds")
	MATCHER_BIND(drift_halflife, get_drift_halflife, "seconds")
	MATCHER_BIND(maximum_drift, get_maximum_drift, "distance")
	MATCHER_BIND(maximum_drift_angle, get_maximum_drift_angle, "radians")
	MATCHER_BIND(playback_warp, get_playback_warp, "warp")
	MATCHER_BIND(foot_lock, is_foot_lock, "enabled")
	MATCHER_BIND(foot_unlock_distance, get_foot_unlock_distance, "distance")
	MATCHER_BIND(foot_unlock_halflife, get_foot_unlock_halflife, "seconds")
	MATCHER_BIND(foot_step_duration, get_foot_step_duration, "seconds")
	MATCHER_BIND(foot_step_height, get_foot_step_height, "height")
#undef MATCHER_BIND

	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "database", PROPERTY_HINT_RESOURCE_TYPE, MotionDatabase::get_class_static()), "set_database", "get_database");
	ADD_PROPERTY(PropertyInfo(Variant::NODE_PATH, "root_node", PROPERTY_HINT_NODE_PATH_VALID_TYPES, "Node3D"), "set_root_node", "get_root_node");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "apply_root_motion"), "set_apply_root_motion", "is_applying_root_motion");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "callback_mode_process", PROPERTY_HINT_ENUM, "Physics,Idle,Manual"), "set_callback_mode_process", "get_callback_mode_process");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "hidden_mode", PROPERTY_HINT_ENUM, "Stop,Root Motion Only,Full"), "set_hidden_mode", "get_hidden_mode");
	ADD_PROPERTY(PropertyInfo(Variant::NODE_PATH, "visibility_notifier", PROPERTY_HINT_NODE_PATH_VALID_TYPES, "VisibleOnScreenNotifier3D"), "set_visibility_notifier", "get_visibility_notifier");
	ADD_GROUP("Wanted", "");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "desired_velocity", PROPERTY_HINT_NONE, "suffix:m/s"), "set_desired_velocity", "get_desired_velocity");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "desired_facing"), "set_desired_facing", "get_desired_facing");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_STRING_ARRAY, "required_tags"), "set_required_tags", "get_required_tags");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_STRING_ARRAY, "excluded_tags"), "set_excluded_tags", "get_excluded_tags");
	ADD_GROUP("Trajectory", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "velocity_halflife", PROPERTY_HINT_RANGE, "0.01,2,0.01,or_greater,suffix:s"), "set_velocity_halflife", "get_velocity_halflife");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "facing_halflife", PROPERTY_HINT_RANGE, "0.01,2,0.01,or_greater,suffix:s"), "set_facing_halflife", "get_facing_halflife");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "drift_halflife", PROPERTY_HINT_RANGE, "0.001,2,0.001,or_greater,suffix:s"), "set_drift_halflife", "get_drift_halflife");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "maximum_drift", PROPERTY_HINT_RANGE, "0,2,0.01,or_greater,suffix:m"), "set_maximum_drift", "get_maximum_drift");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "maximum_drift_angle", PROPERTY_HINT_RANGE, "0,180,0.1,radians_as_degrees"), "set_maximum_drift_angle", "get_maximum_drift_angle");
	ADD_GROUP("Matching", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "search_interval", PROPERTY_HINT_RANGE, "0,1,0.01,or_greater,suffix:s"), "set_search_interval", "get_search_interval");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "continuing_bias", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_continuing_bias", "get_continuing_bias");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "blend_halflife", PROPERTY_HINT_RANGE, "0.001,1,0.001,or_greater,suffix:s"), "set_blend_halflife", "get_blend_halflife");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "playback_warp", PROPERTY_HINT_RANGE, "0,0.9,0.01"), "set_playback_warp", "get_playback_warp");
	ADD_GROUP("Foot Lock", "foot_");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "foot_lock"), "set_foot_lock", "is_foot_lock");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "foot_unlock_distance", PROPERTY_HINT_RANGE, "0,1,0.01,or_greater,suffix:m"), "set_foot_unlock_distance", "get_foot_unlock_distance");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "foot_unlock_halflife", PROPERTY_HINT_RANGE, "0.001,1,0.001,or_greater,suffix:s"), "set_foot_unlock_halflife", "get_foot_unlock_halflife");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "foot_step_duration", PROPERTY_HINT_RANGE, "0.05,1,0.01,or_greater,suffix:s"), "set_foot_step_duration", "get_foot_step_duration");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "foot_step_height", PROPERTY_HINT_RANGE, "0,0.5,0.01,or_greater,suffix:m"), "set_foot_step_height", "get_foot_step_height");

	ADD_SIGNAL(MethodInfo("advanced"));
	ADD_SIGNAL(MethodInfo("animation_changed", PropertyInfo(Variant::STRING_NAME, "animation"), PropertyInfo(Variant::FLOAT, "time")));

	BIND_ENUM_CONSTANT(CALLBACK_MODE_PROCESS_PHYSICS);
	BIND_ENUM_CONSTANT(CALLBACK_MODE_PROCESS_IDLE);
	BIND_ENUM_CONSTANT(CALLBACK_MODE_PROCESS_MANUAL);
	BIND_ENUM_CONSTANT(HIDDEN_MODE_STOP);
	BIND_ENUM_CONSTANT(HIDDEN_MODE_ROOT_MOTION_ONLY);
	BIND_ENUM_CONSTANT(HIDDEN_MODE_FULL);
}
