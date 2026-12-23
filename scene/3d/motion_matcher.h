/**************************************************************************/
/*  motion_matcher.h                                                      */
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

#include "scene/3d/skeleton_modifier_3d.h"
#include "scene/resources/3d/motion_database.h"

class MotionMatcher : public SkeletonModifier3D {
	GDCLASS(MotionMatcher, SkeletonModifier3D);

public:
	enum CallbackModeProcess {
		CALLBACK_MODE_PROCESS_PHYSICS,
		CALLBACK_MODE_PROCESS_IDLE,
		CALLBACK_MODE_PROCESS_MANUAL,
	};

	enum HiddenMode {
		HIDDEN_MODE_STOP,
		HIDDEN_MODE_ROOT_MOTION_ONLY,
		HIDDEN_MODE_FULL,
	};

private:
	struct DrivenBone {
		int bone = -1; // In the skeleton.
		int source = -1; // In MotionDatabaseData::bone_names.
		bool has_position = false;
		Quaternion rest_rotation;
		Vector3 rest_position;
	};

	struct Pose {
		LocalVector<Quaternion> rotations;
		LocalVector<Vector3> positions;
	};

	// What is left of the difference to the old clip, as a rotation vector and an offset, and how fast it changes.
	struct BoneOffset {
		Vector3 rotation;
		Vector3 rotation_velocity;
		Vector3 position;
		Vector3 position_velocity;
	};

	struct Foot {
		int thigh = -1; // -1: the foot can not be locked, its leg has fewer than two bones above it.
		int shin = -1;
		int foot = -1;
		int toe = -1;
		bool contact = false;
		bool locked = false;
		Vector3 lock_position; // World.
		Vector3 offset; // World, on the ground: from the animated toe to the placed one.
		Vector3 offset_velocity;
		float lift = 0.0f; // World: what is left of the height of a step that was broken off.
		float lift_velocity = 0.0f;
		float step_time = -1.0f; // Since a corrective step began; -1 is none.
		Vector3 step_from; // World.
		Vector3 step_to;
		Vector3 knee_forward; // The way the knee points, in the space of the thigh.
	};

	struct Playback {
		int clip = -1;
		float time = 0.0f;
	};

	Ref<MotionDatabase> database;
	NodePath root_node;
	bool apply_root_motion = true;
	CallbackModeProcess callback_mode_process = CALLBACK_MODE_PROCESS_IDLE;
	HiddenMode hidden_mode = HIDDEN_MODE_STOP;
	NodePath visibility_notifier;

	Vector3 desired_velocity;
	Vector3 desired_facing;
	PackedStringArray required_tags;
	PackedStringArray excluded_tags;

	float search_interval = 0.1f;
	float continuing_bias = 0.2f;
	float blend_halflife = 0.1f;
	float velocity_halflife = 0.3f;
	float facing_halflife = 0.25f;
	float drift_halflife = 0.1f;
	float maximum_drift = 0.08f;
	float maximum_drift_angle = 0.35f;
	float playback_warp = 0.1f;
	bool foot_lock = true;
	float foot_unlock_distance = 0.2f;
	float foot_unlock_halflife = 0.08f;
	float foot_step_duration = 0.22f;
	float foot_step_height = 0.06f;

	// What a new skeleton or database makes anew.
	Ref<MotionDatabaseData> data;
	bool bound = false;
	ObjectID bound_skeleton;
	uint64_t bound_version = 0;
	LocalVector<DrivenBone> driven;
	LocalVector<Foot> feet;
	uint32_t required_mask = 0;
	uint32_t excluded_mask = 0;
	bool tags_impossible = false;
	bool tags_dirty = true;

	// The body the wanted velocity and facing push along, on springs. The character follows it.
	Vector2 body_velocity;
	Vector2 body_acceleration;
	MotionPlanar body;
	float body_yaw_velocity = 0.0f;
	MotionPlanar expected; // Where the last step left the character.
	bool placed = false;

	LocalVector<MotionPlanar> prediction; // World, one per trajectory time.
	Playback playing;
	Playback leaving; // The clip to blend away from, until the next pose is made. clip is -1 without one.
	Vector2 root_velocity; // Of the clip and the blend, in the character's space.
	float root_yaw_velocity = 0.0f;
	Vector2 root_offset_velocity; // What is left of the old clip's root velocity.
	float root_offset_yaw_velocity = 0.0f;
	Vector3 root_motion_position;
	Quaternion root_motion_rotation;

	float search_wait = 0.0f;
	float search_age = 0.0f;
	bool search_forced = true;
	Vector2 searched_velocity;
	Vector2 searched_facing;
	MotionDatabaseData::SearchScratch scratch;
	int search_count = 0;
	int last_search_usec = 0;
	float last_search_cost = 0.0f;

	float pose_delta = 0.0f; // Time since the last pose.
	Pose pose;
	Pose previous_pose; // The last two poses, before the foot lock.
	Pose blend_from;
	Pose blend_ahead;
	LocalVector<BoneOffset> offsets;
	bool pose_valid = false;
	bool velocity_valid = false;
	bool pose_was_shown = false; // The pose before this one was made in the step before.
	float previous_pose_delta = 0.0f;
	Transform3D previous_skeleton;
	Pose older_pose;
	bool blending = false;
	float blend_age = 0.0f;

	static uint32_t next_phase;

	void _database_changed();
	void _update_process();
	bool _bind();
	bool _is_hidden() const;
	Node3D *_get_root_node() const;
	MotionPlanar _get_character(const Transform3D &p_skeleton) const;

	static void _spring_velocity(Vector2 &r_position, Vector2 &r_velocity, Vector2 &r_acceleration, const Vector2 &p_goal, float p_halflife, float p_time);
	static void _spring_angle(float &r_angle, float &r_velocity, float p_goal, float p_halflife, float p_time);
	float _get_yaw_goal(float p_yaw) const;
	MotionPlanar _predict_at(float p_time) const;
	void _predict();
	void _search(const MotionPlanar &p_character, float p_scale);
	void _play(int p_row);
	void _step(double p_delta);

	void _sample(const Playback &p_playback, Pose &r_pose) const;
	void _start_blend();
	void _blend(float p_delta);
	Transform3D _get_global(const Skeleton3D *p_skeleton, int p_bone) const;
	void _set_global_rotation(const Skeleton3D *p_skeleton, int p_bone, const Basis &p_rotation);
	void _release_feet();
	void _lock_feet(const Skeleton3D *p_skeleton, float p_delta);
	LocalVector<int> bone_to_driven; // Skeleton bone to index in driven, or -1.

protected:
	static void _bind_methods();
	void _notification(int p_what);
	virtual void _set_active(bool p_active) override;
	virtual void _skeleton_changed(Skeleton3D *p_old, Skeleton3D *p_new) override;
	virtual void _process_modification(double p_delta) override;

public:
	virtual PackedStringArray get_configuration_warnings() const override;
	virtual bool has_process() const override { return true; }

	void set_database(const Ref<MotionDatabase> &p_database);
	Ref<MotionDatabase> get_database() const { return database; }
	void set_root_node(const NodePath &p_path);
	NodePath get_root_node() const { return root_node; }
	void set_apply_root_motion(bool p_apply) { apply_root_motion = p_apply; }
	bool is_applying_root_motion() const { return apply_root_motion; }
	void set_callback_mode_process(CallbackModeProcess p_mode);
	CallbackModeProcess get_callback_mode_process() const { return callback_mode_process; }
	void set_hidden_mode(HiddenMode p_mode) { hidden_mode = p_mode; }
	HiddenMode get_hidden_mode() const { return hidden_mode; }
	void set_visibility_notifier(const NodePath &p_path) { visibility_notifier = p_path; }
	NodePath get_visibility_notifier() const { return visibility_notifier; }

	void set_desired_velocity(const Vector3 &p_velocity);
	Vector3 get_desired_velocity() const { return desired_velocity; }
	void set_desired_facing(const Vector3 &p_direction);
	Vector3 get_desired_facing() const { return desired_facing; }
	void set_required_tags(const PackedStringArray &p_tags);
	PackedStringArray get_required_tags() const { return required_tags; }
	void set_excluded_tags(const PackedStringArray &p_tags);
	PackedStringArray get_excluded_tags() const { return excluded_tags; }

	void set_search_interval(float p_seconds);
	float get_search_interval() const { return search_interval; }
	void set_continuing_bias(float p_bias);
	float get_continuing_bias() const { return continuing_bias; }
	void set_blend_halflife(float p_seconds);
	float get_blend_halflife() const { return blend_halflife; }
	void set_velocity_halflife(float p_seconds);
	float get_velocity_halflife() const { return velocity_halflife; }
	void set_facing_halflife(float p_seconds);
	float get_facing_halflife() const { return facing_halflife; }
	void set_drift_halflife(float p_seconds);
	float get_drift_halflife() const { return drift_halflife; }
	void set_maximum_drift(float p_distance);
	float get_maximum_drift() const { return maximum_drift; }
	void set_maximum_drift_angle(float p_angle);
	float get_maximum_drift_angle() const { return maximum_drift_angle; }
	void set_playback_warp(float p_warp);
	float get_playback_warp() const { return playback_warp; }
	void set_foot_lock(bool p_enabled);
	bool is_foot_lock() const { return foot_lock; }
	void set_foot_unlock_distance(float p_distance);
	float get_foot_unlock_distance() const { return foot_unlock_distance; }
	void set_foot_unlock_halflife(float p_seconds);
	float get_foot_unlock_halflife() const { return foot_unlock_halflife; }

	void set_foot_step_duration(float p_seconds);
	float get_foot_step_duration() const { return foot_step_duration; }
	void set_foot_step_height(float p_height);
	float get_foot_step_height() const { return foot_step_height; }

	void advance(double p_delta);
	void reset();

	Vector3 get_root_motion_position() const { return root_motion_position; }
	Quaternion get_root_motion_rotation() const { return root_motion_rotation; }
	Vector3 get_velocity() const;
	Transform3D predict(float p_seconds) const;
	PackedVector3Array get_predicted_positions() const;
	PackedVector3Array get_predicted_directions() const;
	StringName get_current_animation() const;
	float get_current_time() const;
	int get_current_frame() const;
	bool has_foot_contact(int p_foot) const;
	bool is_foot_locked(int p_foot) const;
	int get_search_count() const { return search_count; }
	int get_last_search_usec() const { return last_search_usec; }
	float get_last_search_cost() const { return last_search_cost; }

	MotionMatcher();
};

VARIANT_ENUM_CAST(MotionMatcher::CallbackModeProcess);
VARIANT_ENUM_CAST(MotionMatcher::HiddenMode);
