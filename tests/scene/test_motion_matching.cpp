/**************************************************************************/
/*  test_motion_matching.cpp                                              */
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

TEST_FORCE_LINK(test_motion_matching)

#ifndef _3D_DISABLED

#include "core/io/resource_loader.h"
#include "core/io/resource_saver.h"
#include "core/math/random_pcg.h"
#include "core/object/callable_mp.h"
#include "core/object/message_queue.h"
#include "core/os/os.h"
#include "scene/3d/motion_matcher.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"
#include "scene/resources/packed_scene.h"
#include "tests/signal_watcher.h"
#include "tests/test_utils.h"

namespace TestMotionMatching {

// Recorded walks, runs, turns, starts and stops; see tests/data/motion_matching/LICENSE.txt.
static Ref<AnimationLibrary> load_library() {
	return ResourceLoader::load(TestUtils::get_data_path("motion_matching/motion_library.res"));
}

static Skeleton3D *load_skeleton() {
	const Ref<PackedScene> scene = ResourceLoader::load(TestUtils::get_data_path("motion_matching/motion_skeleton.scn"));
	return scene.is_valid() ? Object::cast_to<Skeleton3D>(scene->instantiate()) : nullptr;
}

static Dictionary tag_by_name(const Ref<AnimationLibrary> &p_library) {
	Dictionary tags;
	LocalVector<StringName> names;
	p_library->get_animation_list(&names);
	for (const StringName &name : names) {
		PackedStringArray list;
		for (const char *tag : { "idle", "walk", "run", "turn", "crouch" }) {
			if (String(name).contains(tag)) {
				list.push_back(tag);
			}
		}
		tags[name] = list;
	}
	return tags;
}

static Ref<MotionDatabase> make_database(const Skeleton3D *p_skeleton, const Ref<AnimationLibrary> &p_library) {
	Ref<MotionDatabase> database;
	database.instantiate();
	database->set_animation_library(p_library);
	database->set_animation_tags(tag_by_name(p_library));
	CHECK(database->build(const_cast<Skeleton3D *>(p_skeleton)) == OK);
	return database;
}

// The same clips at other speeds, until there are ten minutes of them.
static Ref<AnimationLibrary> make_long_library() {
	const Ref<AnimationLibrary> source = load_library();
	Ref<AnimationLibrary> result;
	result.instantiate();
	LocalVector<StringName> names;
	source->get_animation_list(&names);
	double seconds = 0.0;
	for (int turn = 0; seconds < 600.0; turn++) {
		const double speed = 0.7 + 0.6 * Math::fmod(turn * 0.618034, 1.0);
		for (const StringName &name : names) {
			const Ref<Animation> animation = source->get_animation(name)->duplicate();
			for (int t = 0; t < animation->get_track_count(); t++) {
				const int keys = animation->track_get_key_count(t);
				LocalVector<Variant> values;
				LocalVector<double> times;
				for (int k = 0; k < keys; k++) {
					values.push_back(animation->track_get_key_value(t, k));
					times.push_back(animation->track_get_key_time(t, k));
				}
				for (int k = keys - 1; k >= 0; k--) {
					animation->track_remove_key(t, k);
				}
				for (int k = 0; k < keys; k++) {
					animation->track_insert_key(t, times[k] * speed, values[k]);
				}
			}
			animation->set_length(animation->get_length() * speed);
			result->add_animation(vformat("%s_%d", name, turn), animation);
			seconds += animation->get_length();
			if (seconds >= 600.0) {
				break;
			}
		}
	}
	return result;
}

struct Stage {
	Node3D *actor = nullptr;
	Skeleton3D *skeleton = nullptr;
	MotionMatcher *matcher = nullptr;
	int toes[2] = {};
	Vector3 toe_positions[2]; // World, as shown.
	LocalVector<Vector3> joints; // World, as shown.
	int poses = 0;

	void posed() {
		poses++;
		joints.resize(skeleton->get_bone_count());
		for (int b = 0; b < skeleton->get_bone_count(); b++) {
			joints[b] = skeleton->get_global_transform().xform(skeleton->get_bone_global_pose(b).origin);
		}
		for (int f = 0; f < 2; f++) {
			toe_positions[f] = joints[toes[f]];
		}
	}

	static void on_posed(uint64_t p_stage) {
		((Stage *)p_stage)->posed();
	}

	explicit Stage(const Ref<MotionDatabase> &p_database) {
		actor = memnew(Node3D);
		skeleton = load_skeleton();
		matcher = memnew(MotionMatcher);
		matcher->set_database(p_database);
		matcher->set_excluded_tags({ "crouch" });
		skeleton->add_child(matcher);
		actor->add_child(skeleton);
		SceneTree::get_singleton()->get_root()->add_child(actor);
		toes[0] = skeleton->find_bone("LeftToes");
		toes[1] = skeleton->find_bone("RightToes");
		matcher->connect("modification_processed", callable_mp_static(&Stage::on_posed).bind((uint64_t)this));
	}

	~Stage() {
		memdelete(actor);
	}

	void step(double p_delta = 1.0 / 60.0) {
		SceneTree::get_singleton()->process(p_delta);
	}
};

struct Leg {
	float seconds;
	float speed;
	float heading; // Degrees.
};

struct RouteResult {
	int plants = 0;
	float worst_slide = 0.0f; // While a foot is planted.
	float worst_error = 0.0f; // From the path foreseen a second before, when the wish stayed the same.
	float distance = 0.0f;
	float worst_jump = 0.0f; // Of any joint: the change of its speed in one frame, in metres per frame.
	int switches = 0;
};

static RouteResult walk_route(Stage &p_stage, const LocalVector<Leg> &p_route) {
	constexpr int RATE = 60;
	RouteResult result;
	LocalVector<Vector3> foreseen;
	LocalVector<Vector3> positions;
	LocalVector<int> same_since; // Frame.
	LocalVector<Vector3> before;
	LocalVector<Vector3> older;
	bool planted[2] = {};
	Vector3 planted_at[2];
	StringName animation;
	int wish_frame = 0;
	for (const Leg &leg : p_route) {
		p_stage.matcher->set_desired_velocity(Vector3(0, 0, leg.speed).rotated(Vector3(0, 1, 0), Math::deg_to_rad(leg.heading)));
		wish_frame = positions.size();
		for (int i = 0; i < int(leg.seconds * RATE); i++) {
			p_stage.step();
			const Vector3 position = p_stage.actor->get_global_position();
			if (!positions.is_empty()) {
				result.distance += position.distance_to(positions[positions.size() - 1]);
			}
			positions.push_back(position);
			foreseen.push_back(p_stage.matcher->predict(1.0).origin);
			same_since.push_back(wish_frame);
			const int then = (int)positions.size() - 1 - RATE;
			if (then >= wish_frame) {
				result.worst_error = MAX(result.worst_error, foreseen[then].distance_to(position));
			}

			// Planted, by the clip that plays and by where the foot is, whatever the lock thinks of it.
			const int contacts = p_stage.matcher->get_database()->get_frame_contacts(p_stage.matcher->get_current_frame());
			for (int f = 0; f < 2; f++) {
				const Vector3 toe = p_stage.toe_positions[f];
				const float rest = p_stage.skeleton->get_bone_global_rest(p_stage.toes[f]).origin.y;
				const bool on_ground = (contacts & (1 << f)) && toe.y < rest + 0.02f;
				if (on_ground && !planted[f]) {
					planted_at[f] = toe;
					result.plants++;
				}
				planted[f] = on_ground;
				if (on_ground) {
					result.worst_slide = MAX(result.worst_slide, Vector2(toe.x - planted_at[f].x, toe.z - planted_at[f].z).length());
				}
			}
			if (older.size()) {
				for (uint32_t b = 0; b < older.size(); b++) {
					result.worst_jump = MAX(result.worst_jump, (p_stage.joints[b] - before[b] * 2.0f + older[b]).length());
				}
			}
			older = before;
			before = p_stage.joints;
			if (p_stage.matcher->get_current_animation() != animation) {
				animation = p_stage.matcher->get_current_animation();
				result.switches++;
			}
		}
	}
	return result;
}

static LocalVector<Leg> make_route() {
	return { { 1.5, 0.0, 0 }, { 3.5, 1.4, 0 }, { 3.0, 1.4, 90 }, { 2.0, 0.0, 90 }, { 3.0, 1.4, 180 }, { 3.0, 1.4, 225 }, { 3.0, 1.4, 60 }, { 2.0, 0.0, 60 }, { 2.5, 1.4, 60 }, { 1.5, 3.0, 0 }, { 2.0, 1.4, 0 }, { 2.5, 0.0, 0 } };
}

TEST_CASE("[MotionDatabase] Built from recorded clips") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<AnimationLibrary> library = load_library();
	REQUIRE(library.is_valid());
	const Ref<MotionDatabase> database = make_database(skeleton, library);
	REQUIRE(database->is_built());
	CHECK(database->get_duration() == doctest::Approx(94.1).epsilon(0.01));
	CHECK_MESSAGE(database->get_frame_count() > 94 * 30, "30 frames for each second.");
	CHECK_MESSAGE(database->get_feature_count() == 27, "3 positions and 3 directions of 2 numbers; 2 feet and the hips.");
	CHECK(database->get_memory_usage() > database->get_frame_count() * 27 * 4);

	const Ref<MotionDatabaseData> data = database->get_data();
	bool walk_seen = false;
	bool turn_seen = false;
	for (const MotionDatabaseData::Clip &clip : data->clips) {
		if (clip.name == StringName("m_walk_neutral")) {
			walk_seen = true;
			CHECK(clip.loop);
			CHECK(clip.entry_count == clip.row_count);
			int planted[4] = {};
			for (int i = 0; i < clip.row_count; i++) {
				const float *row = data->get_row(clip.first_row + i);
				const int at = data->trajectory_position_offset(2);
				CHECK_MESSAGE(row[at] / data->scale[at] + data->mean[at] == doctest::Approx(0.0).epsilon(0.1), "It walks straight on, whatever the hips do...");
				CHECK_MESSAGE(row[at + 1] / data->scale[at + 1] + data->mean[at + 1] == doctest::Approx(1.4).epsilon(0.05), "... at 1.4 m/s, also over the seam of the loop.");
				planted[data->contacts[clip.first_row + i]]++;
			}
			CHECK_MESSAGE(planted[1] > 5, "Left foot alone on the ground.");
			CHECK_MESSAGE(planted[2] > 5, "Right foot alone on the ground.");
			CHECK_MESSAGE(planted[0] < 10, "Hardly ever neither: only while a foot rolls down from its heel.");
			const MotionPlanar one = data->sample_root(clip, 0.1f);
			const MotionPlanar later = data->sample_root(clip, 0.1f + 3.0f * clip.length);
			CHECK_MESSAGE(later.position.y - one.position.y == doctest::Approx(3.0f * 1.496f).epsilon(0.01), "Playing on past the end carries the way along.");
			const MotionPlanar earlier = data->sample_root(clip, 0.1f - 2.0f * clip.length);
			CHECK(earlier.position.y - one.position.y == doctest::Approx(-2.0f * 1.496f).epsilon(0.01));
		} else if (clip.name == StringName("m_turn_left_90")) {
			turn_seen = true;
			const MotionPlanar start = data->sample_root(clip, 0.0f);
			const MotionPlanar end = data->sample_root(clip, clip.length);
			CHECK_MESSAGE(Math::rad_to_deg(start.relative(end).yaw) == doctest::Approx(90.0).epsilon(0.05), "Left is a positive turn around Y.");
			CHECK_MESSAGE(clip.entry_count == clip.row_count - 6, "The last 0.2 s of a clip that ends are no place to jump to.");
		}
	}
	CHECK(walk_seen);
	CHECK(turn_seen);
	memdelete(skeleton);
}

TEST_CASE("[MotionDatabase] Wrong settings are refused") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	Ref<MotionDatabase> database;
	database.instantiate();
	ERR_PRINT_OFF;
	CHECK(database->build(skeleton) == ERR_UNCONFIGURED);
	CHECK_FALSE(database->is_built());
	database->set_animation_library(load_library());
	database->set_hip_bone("Nothing");
	CHECK(database->build(skeleton) == ERR_DOES_NOT_EXIST);
	CHECK(database->build_threaded(skeleton) == ERR_DOES_NOT_EXIST);
	CHECK_FALSE(database->is_building());
	database->set_hip_bone("Hips");
	database->set_toe_bones({ "LeftToes" });
	CHECK(database->build(skeleton) == ERR_INVALID_PARAMETER);
	database->set_toe_bones(PackedStringArray());
	CHECK_MESSAGE(database->build(skeleton) == OK, "Toes are optional.");
	database->set_trajectory_times(PackedFloat32Array());
	CHECK(database->build(skeleton) == ERR_INVALID_PARAMETER);
	CHECK_MESSAGE(database->is_built(), "A failed build keeps the old data.");
	CHECK(database->find_pose(PackedFloat32Array({ 1, 2, 3 }), PackedStringArray(), PackedStringArray(), false).is_empty());
	ERR_PRINT_ON;
	memdelete(skeleton);
}

TEST_CASE("[SceneTree][MotionDatabase] Built on another thread") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<AnimationLibrary> library = load_library();
	const Ref<MotionDatabase> now = make_database(skeleton, library);
	Ref<MotionDatabase> later;
	later.instantiate();
	later->set_animation_library(library);
	later->set_animation_tags(tag_by_name(library));
	SIGNAL_WATCH(later.ptr(), "build_finished");
	CHECK(later->build_threaded(skeleton) == OK);
	CHECK(later->is_building());
	CHECK_FALSE(later->is_built());
	for (int i = 0; i < 2000 && later->is_building(); i++) {
		OS::get_singleton()->delay_usec(1000);
		MessageQueue::get_singleton()->flush();
	}
	CHECK_FALSE(later->is_building());
	SIGNAL_CHECK("build_finished", { { OK } });
	SIGNAL_UNWATCH(later.ptr(), "build_finished");
	CHECK_MESSAGE(later->get_data()->encode() == now->get_data()->encode(), "The same data, to the last byte.");

	CHECK(later->build_threaded(skeleton) == OK);
	CHECK(later->wait_for_build() == OK);
	CHECK(later->build_threaded(skeleton) == OK);
	later.unref(); // In the middle of the build. Must neither crash nor leak.
	MessageQueue::get_singleton()->flush();
	memdelete(skeleton);
}

TEST_CASE("[SceneTree][MotionDatabase] An earlier build's message leaves the next build running") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<AnimationLibrary> long_library = make_long_library();
	Ref<MotionDatabase> database;
	database.instantiate();
	database->set_animation_library(load_library());
	CHECK(database->build_threaded(skeleton) == OK);
	CHECK(database->wait_for_build() == OK);
	database->set_animation_library(long_library);
	SIGNAL_WATCH(database.ptr(), "build_finished");
	CHECK(database->build_threaded(skeleton) == OK);
	MessageQueue::get_singleton()->flush(); // The first build's message is in the queue.
	CHECK_MESSAGE(database->is_building(), "The message neither waits for the new build nor ends it.");
	SIGNAL_CHECK_FALSE("build_finished");
	CHECK(database->wait_for_build() == OK);
	CHECK(database->get_duration() >= 599.0f);
	MessageQueue::get_singleton()->flush();
	SIGNAL_CHECK("build_finished", { { OK } });
	SIGNAL_UNWATCH(database.ptr(), "build_finished");
	memdelete(skeleton);
}

TEST_CASE("[MotionDatabase] The search finds what trying every frame finds") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, load_library());
	const Ref<MotionDatabaseData> data = database->get_data();
	bool unknown;
	const uint32_t walk = data->get_tag_mask({ "walk" }, unknown);
	CHECK_FALSE(unknown);
	const uint32_t turn = data->get_tag_mask({ "turn" }, unknown);
	data->get_tag_mask({ "swim" }, unknown);
	CHECK(unknown);

	RandomPCG random(1234);
	MotionDatabaseData::SearchScratch scratch;
	int wrong = 0;
	int wrong_naive = 0;
	int wrong_tags = 0;
	int64_t tested = 0;
	constexpr int QUERIES = 4000;
	for (int q = 0; q < QUERIES; q++) {
		float query[MotionDatabaseData::MAX_STRIDE] = {};
		const float *row = data->get_row(random.rand(data->row_count));
		const float noise = (q % 4) * 0.5f; // Exact frames, near ones, and far ones.
		for (int d = 0; d < data->dimensions; d++) {
			query[d] = row[d] + random.randfn(0.0, 1.0) * noise;
		}
		const uint32_t required = q % 3 == 1 ? walk : 0;
		const uint32_t excluded = q % 5 == 2 ? turn : 0;
		const float limit = q % 7 == 3 ? random.randf() * 20.0f : FLT_MAX;
		const MotionDatabaseData::SearchResult fast = data->search(query, required, excluded, limit, scratch);
		const MotionDatabaseData::SearchResult slow = data->search_brute_force(query, required, excluded, limit);
		tested += scratch.rows_tested;
		wrong += fast.row != slow.row || fast.cost != slow.cost;

		// Written out here once more, as simply as can be.
		int naive_row = -1;
		double naive_cost = limit;
		for (const MotionDatabaseData::Clip &clip : data->clips) {
			if ((required && !(clip.tags & required)) || (clip.tags & excluded)) {
				continue;
			}
			for (int r = clip.first_row; r < clip.first_row + clip.entry_count; r++) {
				double cost = 0.0;
				for (int d = 0; d < data->dimensions; d++) {
					const double difference = double(query[d]) - data->get_row(r)[d];
					cost += difference * difference;
				}
				if (cost < naive_cost) {
					naive_cost = cost;
					naive_row = r;
				}
			}
		}
		if (fast.row != naive_row && (fast.row < 0 || naive_row < 0 || Math::abs(naive_cost - fast.cost) > 1e-3)) {
			wrong_naive++;
		}
		if (fast.row >= 0) {
			const uint32_t tags = data->clips[data->row_clips[fast.row]].tags;
			wrong_tags += (tags & required) != required || (tags & excluded);
		}
	}
	CHECK_MESSAGE(wrong == 0, "Row and cost are the same to the last bit.");
	CHECK(wrong_naive == 0);
	CHECK(wrong_tags == 0);
	CHECK_MESSAGE(tested < int64_t(QUERIES) * data->row_count / 2, "And most frames were never looked at.");

	const Dictionary found = database->find_pose(database->get_frame_features(500), PackedStringArray(), PackedStringArray(), false);
	CHECK(float(found["cost"]) == 0.0f);
	CHECK(database->get_frame_features(found["frame"]) == database->get_frame_features(500));
	CHECK(database->find_pose(database->get_frame_features(500), { "swim" }, PackedStringArray(), false).is_empty());
	memdelete(skeleton);
}

TEST_CASE("[MotionDatabase] Saved and loaded") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, load_library());
	const String path = TestUtils::get_temp_path("motion_database.res");
	REQUIRE(ResourceSaver::save(database, path) == OK);
	const Ref<MotionDatabase> loaded = ResourceLoader::load(path, "", ResourceFormatLoader::CACHE_MODE_IGNORE);
	REQUIRE(loaded.is_valid());
	REQUIRE(loaded->is_built());
	CHECK(loaded->get_frame_count() == database->get_frame_count());
	CHECK(loaded->get_animation_library().is_valid());
	CHECK(loaded->get_data()->features.size() == database->get_data()->features.size());
	bool same = true;
	for (int i = 0; i < database->get_frame_count(); i++) {
		same = same && loaded->get_frame_features(i) == database->get_frame_features(i);
	}
	CHECK_MESSAGE(same, "Loaded, it gives the same answers as fresh.");

	const Vector<uint8_t> bytes = database->get_data()->encode();
	CHECK_MESSAGE(bytes.size() < database->get_frame_count() * 75, "Two bytes for each feature, and little else.");

	// A broken file is refused; it never crashes and never asks for memory it does not fill.
	ERR_PRINT_OFF;
	int accepted = 0;
	for (int size = 0; size < bytes.size(); size += size < 3000 ? 7 : 4001) {
		accepted += MotionDatabaseData::decode(bytes.slice(0, size)).is_valid();
	}
	CHECK(accepted == 0);
	RandomPCG random(99);
	for (int i = 0; i < 400; i++) {
		Vector<uint8_t> damaged = bytes;
		damaged.write[random.rand(3000)] = random.rand(256);
		const Ref<MotionDatabaseData> data = MotionDatabaseData::decode(damaged);
		if (data.is_valid()) {
			CHECK(data->features.size() == (uint32_t)data->row_count * data->stride);
		}
	}
	ERR_PRINT_ON;
	memdelete(skeleton);
}

TEST_CASE("[SceneTree][MotionMatcher] Walks a route") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, load_library());
	memdelete(skeleton);

	RouteResult locked;
	{
		Stage stage(database);
		locked = walk_route(stage, make_route());
	}
	RouteResult loose;
	{
		Stage stage(database);
		stage.matcher->set_foot_lock(false);
		loose = walk_route(stage, make_route());
	}
	MESSAGE(vformat("Route: %.1f m, %d plants, %d clip changes. Foot slide %.2f cm (%.2f cm without the lock). Path error at 1 s %.2f cm. Largest speed change of a joint %.1f cm per frame.",
			locked.distance, locked.plants, locked.switches, locked.worst_slide * 100.0, loose.worst_slide * 100.0, locked.worst_error * 100.0, locked.worst_jump * 100.0));
	CHECK(locked.distance > 25.0f);
	CHECK(locked.plants > 40);
	CHECK(locked.switches > 10);
	CHECK_MESSAGE(locked.worst_slide <= 0.02f, "A planted foot slides 2 cm or less.");
	CHECK_MESSAGE(loose.worst_slide > 0.1f, "The lock is what keeps it there.");
	CHECK_MESSAGE(locked.worst_error <= 0.1f, "A second later it is within 10 cm of where it said it would be.");
	CHECK_MESSAGE(locked.worst_jump < 0.12f, "No joint jumps, not even when the clip changes.");

	// The same for people who can not make up their minds.
	float worst_slide = 0.0f;
	float worst_error = 0.0f;
	int plants = 0;
	RandomPCG random(7);
	for (int i = 0; i < 6; i++) {
		LocalVector<Leg> route;
		float heading = 0.0f;
		for (int k = 0; k < 20; k++) {
			heading += random.random(-180.0f, 180.0f);
			const float speeds[] = { 0.0f, 0.8f, 1.2f, 1.4f, 1.8f, 2.8f };
			route.push_back({ random.random(0.4f, 2.6f), speeds[random.rand(6)], heading });
		}
		Stage stage(database);
		const RouteResult result = walk_route(stage, route);
		worst_slide = MAX(worst_slide, result.worst_slide);
		worst_error = MAX(worst_error, result.worst_error);
		plants += result.plants;
	}
	MESSAGE(vformat("Random routes: %d plants, foot slide %.2f cm, path error at 1 s %.2f cm.", plants, worst_slide * 100.0, worst_error * 100.0));
	CHECK(worst_slide <= 0.02f);
	CHECK(worst_error <= 0.1f);
}

TEST_CASE("[SceneTree][MotionMatcher] A change of clip does not show") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, load_library());
	memdelete(skeleton);
	Stage stage(database);
	stage.matcher->set_foot_lock(false);
	const int hand = stage.skeleton->find_bone("RightHand");
	const int head = stage.skeleton->find_bone("Head");
	stage.matcher->set_desired_velocity(Vector3(0, 0, 1.4));
	for (int i = 0; i < 180; i++) {
		stage.step();
	}
	// From one frame to the next, from walking to standing.
	const Vector3 hand_before = stage.joints[hand] - stage.actor->get_global_position();
	const Vector3 head_before = stage.joints[head] - stage.actor->get_global_position();
	stage.matcher->set_required_tags({ "idle" });
	stage.step();
	CHECK(String(stage.matcher->get_current_animation()).contains("idle"));
	CHECK((stage.joints[hand] - stage.actor->get_global_position()).distance_to(hand_before) < 0.05f);
	CHECK((stage.joints[head] - stage.actor->get_global_position()).distance_to(head_before) < 0.02f);
	// And in the end nothing of the old clip is left.
	stage.matcher->set_desired_velocity(Vector3());
	for (int i = 0; i < 180; i++) {
		stage.step();
	}
	const Ref<Animation> animation = database->get_animation_library()->get_animation(stage.matcher->get_current_animation());
	const int track = animation->find_track(NodePath("Skeleton3D:RightLowerArm"), Animation::TYPE_ROTATION_3D);
	REQUIRE(track >= 0);
	const Quaternion wanted = animation->rotation_track_interpolate(track, stage.matcher->get_current_time());
	const int elbow = stage.skeleton->find_bone("RightLowerArm");
	const int shoulder = stage.skeleton->find_bone("RightUpperArm");
	const Vector3 forearm = (stage.joints[hand] - stage.joints[elbow]).normalized();
	const Vector3 upper_arm = (stage.joints[elbow] - stage.joints[shoulder]).normalized();
	const Vector3 forearm_rest = stage.skeleton->get_bone_rest(hand).origin.normalized();
	const Vector3 elbow_rest = stage.skeleton->get_bone_rest(elbow).origin.normalized();
	CHECK_MESSAGE(forearm.dot(upper_arm) == doctest::Approx(wanted.xform(forearm_rest).dot(elbow_rest)).epsilon(0.002), "The elbow bends as the clip has it.");
}

TEST_CASE("[SceneTree][MotionMatcher] Tags, teleports, scale and root motion for the game to use") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, load_library());
	memdelete(skeleton);

	SUBCASE("Only what the tags allow") {
		Stage stage(database);
		stage.matcher->set_desired_velocity(Vector3(0, 0, 3));
		stage.matcher->set_excluded_tags({ "run", "crouch" });
		for (int i = 0; i < 240; i++) {
			stage.step();
			CHECK_FALSE(String(stage.matcher->get_current_animation()).contains("run"));
		}
		stage.matcher->set_excluded_tags(PackedStringArray());
		stage.matcher->set_required_tags({ "crouch" });
		stage.step();
		CHECK(String(stage.matcher->get_current_animation()).contains("crouch"));
	}
	SUBCASE("A teleport moves the character, not its speed") {
		Stage stage(database);
		stage.matcher->set_desired_velocity(Vector3(0, 0, 1.4));
		for (int i = 0; i < 120; i++) {
			stage.step();
		}
		const Vector3 left = stage.toe_positions[0] - stage.actor->get_global_position();
		const Vector3 right = stage.toe_positions[1] - stage.actor->get_global_position();
		stage.actor->set_global_position(Vector3(100, 5, -40));
		stage.step();
		CHECK(stage.actor->get_global_position().distance_to(Vector3(100, 5, -40)) < 0.05f);
		CHECK(stage.matcher->predict(1.0).origin.distance_to(Vector3(100, 5, -38.6)) < 0.1f);
		CHECK_MESSAGE((stage.toe_positions[0] - Vector3(100, 5, -40)).distance_to(left) < 0.15f, "No foot stays behind.");
		CHECK((stage.toe_positions[1] - Vector3(100, 5, -40)).distance_to(right) < 0.15f);
	}
	SUBCASE("Twice the size, turned model") {
		Stage stage(database);
		stage.actor->set_scale(Vector3(2, 2, 2));
		stage.skeleton->set_rotation(Vector3(0, Math::PI, 0)); // The actor's front is -Z now.
		stage.matcher->set_desired_velocity(Vector3(-2.8, 0, 0));
		for (int i = 0; i < 240; i++) {
			stage.step();
		}
		CHECK(stage.actor->get_scale().is_equal_approx(Vector3(2, 2, 2)));
		CHECK(-stage.actor->get_global_basis().get_column(2).normalized().dot(Vector3(1, 0, 0)) == doctest::Approx(-1.0).epsilon(0.02));
		CHECK_MESSAGE(String(stage.matcher->get_current_animation()).contains("walk"), "A giant walks where a man would run.");
	}
	SUBCASE("Root motion for a body that moves itself") {
		Stage stage(database);
		stage.matcher->set_apply_root_motion(false);
		stage.matcher->set_desired_velocity(Vector3(1.4, 0, 0));
		Transform3D walked;
		for (int i = 0; i < 180; i++) {
			stage.step();
			CHECK(stage.actor->get_position() == walked.origin);
			walked = walked * Transform3D(Basis(stage.matcher->get_root_motion_rotation()), stage.matcher->get_root_motion_position());
			stage.actor->set_transform(walked);
		}
		CHECK(walked.origin.x > 3.0f);
		CHECK(walked.basis.get_column(2).dot(Vector3(1, 0, 0)) > 0.98f);
	}
	SUBCASE("Against a wall") {
		Stage stage(database);
		stage.matcher->set_desired_velocity(Vector3(0, 0, 1.4));
		for (int i = 0; i < 300; i++) {
			stage.step();
			const Vector3 position = stage.actor->get_position();
			stage.actor->set_position(Vector3(position.x, 0, MIN(position.z, 1.0f)));
		}
		stage.matcher->set_desired_velocity(Vector3(0, 0, -1.4));
		for (int i = 0; i < 120; i++) {
			stage.step();
		}
		CHECK_MESSAGE(stage.actor->get_position().z < 0.0f, "Nothing was stored up behind the wall.");
	}
}

TEST_CASE("[SceneTree][MotionMatcher] Nothing runs while it is off or hidden") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, load_library());
	memdelete(skeleton);
	Stage stage(database);
	stage.matcher->set_desired_velocity(Vector3(0, 0, 1.4));
	const auto run = [&]() {
		const int searches = stage.matcher->get_search_count();
		const Vector3 from = stage.actor->get_global_position();
		for (int i = 0; i < 60; i++) {
			stage.step();
		}
		return Vector2(stage.matcher->get_search_count() - searches, stage.actor->get_global_position().distance_to(from));
	};
	CHECK(run().x >= 9);

	stage.matcher->set_active(false);
	CHECK_FALSE(stage.matcher->is_processing_internal());
	CHECK(run() == Vector2());
	stage.matcher->set_active(true);
	CHECK(run().y > 0.5f);

	stage.actor->set_visible(false);
	CHECK(run() == Vector2());
	stage.matcher->set_hidden_mode(MotionMatcher::HIDDEN_MODE_ROOT_MOTION_ONLY);
	const Vector3 toe = stage.toe_positions[0];
	CHECK_MESSAGE(run().y > 0.5f, "It goes on its way unseen...");
	CHECK_MESSAGE(stage.skeleton->get_bone_pose_rotation(stage.toes[0]).is_equal_approx(stage.skeleton->get_bone_rest(stage.toes[0]).basis.get_rotation_quaternion()), "... and nobody poses it.");
	stage.actor->set_visible(true);
	CHECK(run().y > 1.0f);
	CHECK(stage.toe_positions[0].distance_to(toe) > 1.0f);
	CHECK(stage.toe_positions[0].distance_to(stage.actor->get_global_position()) < 1.2f);
}

TEST_CASE("[SceneTree][MotionMatcher] Time for ten minutes of motion and fifty characters") {
	Skeleton3D *skeleton = load_skeleton();
	REQUIRE(skeleton);
	const Ref<MotionDatabase> database = make_database(skeleton, make_long_library());
	memdelete(skeleton);
	CHECK(database->get_duration() >= 599.0f);
	const Ref<MotionDatabaseData> data = database->get_data();

	// The worst kind of question: a body from one place, a path from another.
	RandomPCG random(5);
	MotionDatabaseData::SearchScratch scratch;
	LocalVector<float> times;
	constexpr int BATCH = 20; // The clock counts whole microseconds.
	for (int i = 0; i < 500; i++) {
		float queries[BATCH][MotionDatabaseData::MAX_STRIDE] = {};
		for (int k = 0; k < BATCH; k++) {
			const int path = data->foot_position_offset(0);
			memcpy(queries[k], data->get_row(random.rand(data->row_count)), path * sizeof(float));
			memcpy(queries[k] + path, data->get_row(random.rand(data->row_count)) + path, (data->dimensions - path) * sizeof(float));
		}
		const uint64_t begin = OS::get_singleton()->get_ticks_usec();
		for (int k = 0; k < BATCH; k++) {
			data->search(queries[k], 0, 0, FLT_MAX, scratch);
		}
		times.push_back((OS::get_singleton()->get_ticks_usec() - begin) / 1000.0f / BATCH);
	}
	times.sort();
	const float search_median = times[times.size() / 2];
	const float search_worst = times[times.size() * 99 / 100];

	LocalVector<Stage *> crowd;
	for (int i = 0; i < 50; i++) {
		crowd.push_back(memnew(Stage(database)));
		crowd[i]->actor->set_position(Vector3(i % 10, 0, i / 10) * 3.0f);
	}
	times.clear();
	for (int frame = 0; frame < 360; frame++) {
		if (frame % 40 == 0) {
			for (Stage *E : crowd) {
				E->matcher->set_desired_velocity(Vector3(0, 0, random.random(0.0f, 3.0f)).rotated(Vector3(0, 1, 0), random.random(-3.0f, 3.0f)));
			}
		}
		const uint64_t begin = OS::get_singleton()->get_ticks_usec();
		SceneTree::get_singleton()->process(1.0 / 60.0);
		if (frame >= 40) {
			times.push_back((OS::get_singleton()->get_ticks_usec() - begin) / 1000.0f);
		}
	}
	times.sort();
	const float frame_median = times[times.size() / 2];
	const float frame_high = times[times.size() * 95 / 100];
	for (Stage *E : crowd) {
		memdelete(E);
	}
	MESSAGE(vformat("%d frames, %.0f s, %.2f MB. Search %.4f ms (99th percentile %.4f). 50 characters %.2f ms a frame (95th percentile %.2f).",
			database->get_frame_count(), database->get_duration(), database->get_memory_usage() / 1048576.0, search_median, search_worst, frame_median, frame_high));
	// Twice the targets of 0.2 ms and 10 ms, because the machine may be doing other things.
	CHECK(search_median <= 0.4f);
	CHECK(frame_median <= 20.0f);
	CHECK_MESSAGE(database->get_memory_usage() < 4 * 1024 * 1024, "Ten minutes take less than 4 MB.");
}

} // namespace TestMotionMatching

#endif // _3D_DISABLED
