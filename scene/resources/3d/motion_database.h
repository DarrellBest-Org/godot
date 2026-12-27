/**************************************************************************/
/*  motion_database.h                                                     */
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

#include "core/io/resource.h"
#include "core/object/worker_thread_pool.h"
#include "core/templates/local_vector.h"
#include "scene/resources/animation_library.h"

#include <cfloat>

class Skeleton3D;

// A position on the ground and a turn around the up axis, in the space of the skeleton.
struct MotionPlanar {
	Vector2 position; // X and Z.
	float yaw = 0.0f;

	Vector2 rotate(const Vector2 &p_vector) const;
	Vector2 unrotate(const Vector2 &p_vector) const;
	MotionPlanar compose(const MotionPlanar &p_local) const; // this * p_local
	MotionPlanar relative(const MotionPlanar &p_other) const; // this^-1 * p_other
	Transform3D to_transform() const;
	static float wrap(float p_angle);
	static float direction_to_yaw(const Vector2 &p_direction) { return Math::atan2(p_direction.x, p_direction.y); }
	static Vector2 yaw_to_direction(float p_yaw) { return Vector2(Math::sin(p_yaw), Math::cos(p_yaw)); }
};

// Everything the search and the playback read. Never changes once made, so it can be shared between characters and
// swapped while they hold the old one.
class MotionDatabaseData : public RefCounted {
	GDSOFTCLASS(MotionDatabaseData, RefCounted);

public:
	static constexpr int LEAF_ROWS = 8;
	static constexpr int BRANCH_LEAVES = 8;
	static constexpr int MAX_FEET = 4;
	static constexpr int MAX_TIMES = 8;
	static constexpr int MAX_TAGS = 32;
	static constexpr int MAX_STRIDE = MAX_TIMES * 4 + MAX_FEET * 6 + 4;

	struct Clip {
		StringName name;
		int first_row = 0; // In features and contacts.
		int row_count = 0;
		int entry_count = 0; // The first rows of the clip, the ones the search may jump to.
		int first_root = 0; // In root; a clip has row_count + 1 of them when it loops, else row_count.
		float length = 0.0f;
		float step = 0.0f; // Seconds from one row to the next.
		bool loop = false;
		uint32_t tags = 0;
	};

	struct Box {
		int first_row = 0;
		int row_count = 0;
		int first_leaf = 0; // Branches only.
		int leaf_count = 0;
		uint32_t tags = 0;
	};

	// Tracks of one clip in its Animation, one per entry of bone_names. -1 is none.
	struct ClipTracks {
		Ref<Animation> animation;
		LocalVector<int> rotation;
		LocalVector<int> position;
	};

	struct SearchResult {
		int row = -1;
		float cost = FLT_MAX;
	};

	struct SearchScratch {
		LocalVector<float> bounds;
		int rows_tested = 0;
	};

	LocalVector<Clip> clips;
	LocalVector<String> tag_names;
	LocalVector<String> foot_names;
	LocalVector<String> toe_names;
	String hip_name;
	LocalVector<float> times;
	Vector2 forward = Vector2(0, 1);
	float sample_rate = 30.0f;

	int row_count = 0;
	int dimensions = 0;
	int stride = 0; // dimensions, rounded up to a multiple of 4.
	LocalVector<float> features; // Normalised and weighted, stride per row.
	LocalVector<float> mean; // stride of them.
	LocalVector<float> scale;
	LocalVector<uint8_t> contacts; // One bit per foot.
	LocalVector<int> row_clips;
	LocalVector<MotionPlanar> root;

	LocalVector<Box> leaves;
	LocalVector<Box> branches;
	LocalVector<float> leaf_boxes; // Lowest values, then highest, 2 * stride per box.
	LocalVector<float> branch_boxes;

	// Filled on the main thread from the animation library, after a build or a load.
	bool tracks_bound = false;
	LocalVector<StringName> bone_names;
	LocalVector<ClipTracks> clip_tracks;

	void finish(); // Stride-dependent tables and the boxes, from the rows.
	bool bind_tracks(const Ref<AnimationLibrary> &p_library);

	int trajectory_position_offset(int p_time) const { return p_time * 2; }
	int trajectory_direction_offset(int p_time) const { return (times.size() + p_time) * 2; }
	int foot_position_offset(int p_foot) const { return times.size() * 4 + p_foot * 3; }
	int foot_velocity_offset(int p_foot) const { return times.size() * 4 + (foot_names.size() + p_foot) * 3; }
	int hip_velocity_offset() const { return times.size() * 4 + foot_names.size() * 6; }

	const float *get_row(int p_row) const { return features.ptr() + (size_t)p_row * stride; }
	float normalize(int p_dimension, float p_value) const { return (p_value - mean[p_dimension]) * scale[p_dimension]; }
	uint32_t get_tag_mask(const PackedStringArray &p_tags, bool &r_unknown) const;
	int time_to_row(const Clip &p_clip, float p_time) const;
	MotionPlanar sample_root(const Clip &p_clip, float p_time) const; // Wraps with the travelled distance when it loops.

	static float row_cost(const float *p_a, const float *p_b, int p_stride);
	static float box_cost(const float *p_query, const float *p_box, int p_stride);

	// Finds the row with the lowest cost, the first of them when several tie, if it is below p_limit. Both give the
	// same row and the same cost to the last bit.
	SearchResult search(const float *p_query, uint32_t p_required, uint32_t p_excluded, float p_limit, SearchScratch &r_scratch) const;
	SearchResult search_brute_force(const float *p_query, uint32_t p_required, uint32_t p_excluded, float p_limit) const;

	Vector<uint8_t> encode() const;
	static Ref<MotionDatabaseData> decode(const Vector<uint8_t> &p_bytes);
	int64_t get_memory_usage() const;
};

class MotionDatabase : public Resource {
	GDCLASS(MotionDatabase, Resource);

public:
	struct Settings {
		StringName hip_bone = "Hips";
		StringName root_bone;
		PackedStringArray foot_bones = { "LeftFoot", "RightFoot" };
		PackedStringArray toe_bones = { "LeftToes", "RightToes" };
		Vector3 facing_direction = Vector3(0, 0, 1);
		float sample_rate = 30.0f;
		PackedFloat32Array trajectory_times = { 0.333f, 0.667f, 1.0f };
		float trajectory_position_weight = 2.5f;
		float trajectory_direction_weight = 1.5f;
		float foot_position_weight = 0.75f;
		float foot_velocity_weight = 1.0f;
		float hip_velocity_weight = 1.0f;
		float root_smoothing = 0.4f;
		float contact_speed = 0.35f;
		float contact_height = 0.06f;
		float end_margin = 0.2f;
		Dictionary animation_tags;
	};

private:
	struct BuildBone {
		StringName name;
		int parent = -1; // In BuildJob::bones, always lower than its own index.
		Transform3D rest;
	};

	// What the worker thread reads: a copy of the settings and the skeleton, and the animations themselves.
	struct BuildJob {
		Settings settings;
		LocalVector<StringName> names;
		LocalVector<Ref<Animation>> animations;
		LocalVector<BuildBone> bones;
		int hip = -1;
		int root = -1;
		LocalVector<int> feet;
		LocalVector<int> contacts;
		float motion_scale = 1.0f;
		ObjectID owner;
		uint64_t number = 0; // Tells its message from an earlier build's.
		Ref<MotionDatabaseData> result;
		Error error = OK;
	};

	Settings settings;
	Ref<AnimationLibrary> animation_library;
	mutable Ref<MotionDatabaseData> data;

	BuildJob *job = nullptr;
	WorkerThreadPool::TaskID job_task = WorkerThreadPool::INVALID_TASK_ID;
	uint64_t last_job_number = 0;

	Error _make_job(const Skeleton3D *p_skeleton, BuildJob &r_job) const;
	static void _run_job(BuildJob &r_job);
	static void _run_job_task(void *p_job);
	void _job_done(uint64_t p_number);
	void _set_result(const Ref<MotionDatabaseData> &p_result);

	void _set_data(const Vector<uint8_t> &p_data);
	Vector<uint8_t> _get_data() const;

protected:
	static void _bind_methods();

public:
	void set_animation_library(const Ref<AnimationLibrary> &p_library);
	Ref<AnimationLibrary> get_animation_library() const { return animation_library; }
	void set_hip_bone(const StringName &p_name);
	StringName get_hip_bone() const { return settings.hip_bone; }
	void set_root_bone(const StringName &p_name);
	StringName get_root_bone() const { return settings.root_bone; }
	void set_foot_bones(const PackedStringArray &p_names);
	PackedStringArray get_foot_bones() const { return settings.foot_bones; }
	void set_toe_bones(const PackedStringArray &p_names);
	PackedStringArray get_toe_bones() const { return settings.toe_bones; }
	void set_facing_direction(const Vector3 &p_direction);
	Vector3 get_facing_direction() const { return settings.facing_direction; }
	void set_sample_rate(float p_rate);
	float get_sample_rate() const { return settings.sample_rate; }
	void set_trajectory_times(const PackedFloat32Array &p_times);
	PackedFloat32Array get_trajectory_times() const { return settings.trajectory_times; }
	void set_trajectory_position_weight(float p_weight);
	float get_trajectory_position_weight() const { return settings.trajectory_position_weight; }
	void set_trajectory_direction_weight(float p_weight);
	float get_trajectory_direction_weight() const { return settings.trajectory_direction_weight; }
	void set_foot_position_weight(float p_weight);
	float get_foot_position_weight() const { return settings.foot_position_weight; }
	void set_foot_velocity_weight(float p_weight);
	float get_foot_velocity_weight() const { return settings.foot_velocity_weight; }
	void set_hip_velocity_weight(float p_weight);
	float get_hip_velocity_weight() const { return settings.hip_velocity_weight; }
	void set_root_smoothing(float p_seconds);
	float get_root_smoothing() const { return settings.root_smoothing; }
	void set_contact_speed(float p_speed);
	float get_contact_speed() const { return settings.contact_speed; }
	void set_contact_height(float p_height);
	float get_contact_height() const { return settings.contact_height; }
	void set_end_margin(float p_seconds);
	float get_end_margin() const { return settings.end_margin; }
	void set_animation_tags(const Dictionary &p_tags);
	Dictionary get_animation_tags() const { return settings.animation_tags; }

	Error build(RequiredParam<Skeleton3D> rp_skeleton);
	Error build_threaded(RequiredParam<Skeleton3D> rp_skeleton);
	bool is_building() const { return job != nullptr; }
	Error wait_for_build();
	bool is_built() const { return data.is_valid(); }
	void clear();

	int get_frame_count() const;
	int get_feature_count() const;
	float get_duration() const;
	int64_t get_memory_usage() const;
	StringName get_frame_animation(int p_frame) const;
	float get_frame_time(int p_frame) const;
	int get_frame_contacts(int p_frame) const;
	PackedFloat32Array get_frame_features(int p_frame) const;
	Dictionary find_pose(const PackedFloat32Array &p_features, const PackedStringArray &p_required_tags, const PackedStringArray &p_excluded_tags, bool p_brute_force) const;

	// Null when there is nothing to play. Main thread only: it looks up the animations' tracks the first time.
	Ref<MotionDatabaseData> get_runtime_data() const;
	Ref<MotionDatabaseData> get_data() const { return data; }

	~MotionDatabase();
};
