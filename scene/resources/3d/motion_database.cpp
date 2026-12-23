/**************************************************************************/
/*  motion_database.cpp                                                   */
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

#include "motion_database.h"

#include "core/io/marshalls.h"
#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "scene/3d/skeleton_3d.h"

#if defined(__SSE2__) || defined(_M_X64)
#include <emmintrin.h>
#define MOTION_SSE2
#elif defined(__ARM_NEON) && defined(__aarch64__)
#include <arm_neon.h>
#define MOTION_NEON
#endif

/* ---- MotionPlanar ---- */

Vector2 MotionPlanar::rotate(const Vector2 &p_vector) const {
	const float s = Math::sin(yaw);
	const float c = Math::cos(yaw);
	return Vector2(c * p_vector.x + s * p_vector.y, c * p_vector.y - s * p_vector.x);
}

Vector2 MotionPlanar::unrotate(const Vector2 &p_vector) const {
	const float s = Math::sin(yaw);
	const float c = Math::cos(yaw);
	return Vector2(c * p_vector.x - s * p_vector.y, c * p_vector.y + s * p_vector.x);
}

float MotionPlanar::wrap(float p_angle) {
	return Math::wrapf(p_angle, (float)-Math::PI, (float)Math::PI);
}

MotionPlanar MotionPlanar::compose(const MotionPlanar &p_local) const {
	return { position + rotate(p_local.position), wrap(yaw + p_local.yaw) };
}

MotionPlanar MotionPlanar::relative(const MotionPlanar &p_other) const {
	return { unrotate(p_other.position - position), wrap(p_other.yaw - yaw) };
}

Transform3D MotionPlanar::to_transform() const {
	return Transform3D(Basis(Vector3(0, 1, 0), yaw), Vector3(position.x, 0, position.y));
}

/* ---- MotionDatabaseData ---- */

// The cost is the sum of the squared differences, kept in four running sums. Rounding never makes a sum of larger
// terms smaller, and box_cost() adds its terms in the same order as row_cost(). So a box's cost is never above that of
// a row inside it, not even by the last bit, and skipping a box can not change the answer.

float MotionDatabaseData::row_cost(const float *p_a, const float *p_b, int p_stride) {
#if defined(MOTION_SSE2)
	__m128 sum = _mm_setzero_ps();
	for (int i = 0; i < p_stride; i += 4) {
		const __m128 d = _mm_sub_ps(_mm_loadu_ps(p_a + i), _mm_loadu_ps(p_b + i));
		sum = _mm_add_ps(sum, _mm_mul_ps(d, d));
	}
	alignas(16) float sums[4];
	_mm_store_ps(sums, sum);
#elif defined(MOTION_NEON)
	float32x4_t sum = vdupq_n_f32(0.0f);
	for (int i = 0; i < p_stride; i += 4) {
		const float32x4_t d = vsubq_f32(vld1q_f32(p_a + i), vld1q_f32(p_b + i));
		sum = vaddq_f32(sum, vmulq_f32(d, d));
	}
	float sums[4];
	vst1q_f32(sums, sum);
#else
	float sums[4] = {};
	for (int i = 0; i < p_stride; i += 4) {
		for (int j = 0; j < 4; j++) {
			const float d = p_a[i + j] - p_b[i + j];
			sums[j] += d * d;
		}
	}
#endif
	return (sums[0] + sums[1]) + (sums[2] + sums[3]);
}

float MotionDatabaseData::box_cost(const float *p_query, const float *p_box, int p_stride) {
	const float *lowest = p_box;
	const float *highest = p_box + p_stride;
#if defined(MOTION_SSE2)
	const __m128 zero = _mm_setzero_ps();
	__m128 sum = zero;
	for (int i = 0; i < p_stride; i += 4) {
		const __m128 q = _mm_loadu_ps(p_query + i);
		const __m128 below = _mm_sub_ps(_mm_loadu_ps(lowest + i), q);
		const __m128 above = _mm_sub_ps(q, _mm_loadu_ps(highest + i));
		const __m128 d = _mm_max_ps(_mm_max_ps(below, above), zero);
		sum = _mm_add_ps(sum, _mm_mul_ps(d, d));
	}
	alignas(16) float sums[4];
	_mm_store_ps(sums, sum);
#elif defined(MOTION_NEON)
	const float32x4_t zero = vdupq_n_f32(0.0f);
	float32x4_t sum = zero;
	for (int i = 0; i < p_stride; i += 4) {
		const float32x4_t q = vld1q_f32(p_query + i);
		const float32x4_t below = vsubq_f32(vld1q_f32(lowest + i), q);
		const float32x4_t above = vsubq_f32(q, vld1q_f32(highest + i));
		const float32x4_t d = vmaxq_f32(vmaxq_f32(below, above), zero);
		sum = vaddq_f32(sum, vmulq_f32(d, d));
	}
	float sums[4];
	vst1q_f32(sums, sum);
#else
	float sums[4] = {};
	for (int i = 0; i < p_stride; i += 4) {
		for (int j = 0; j < 4; j++) {
			const float d = MAX(MAX(lowest[i + j] - p_query[i + j], p_query[i + j] - highest[i + j]), 0.0f);
			sums[j] += d * d;
		}
	}
#endif
	return (sums[0] + sums[1]) + (sums[2] + sums[3]);
}

void MotionDatabaseData::finish() {
	row_clips.resize(row_count);
	leaves.clear();
	branches.clear();
	leaf_boxes.clear();
	branch_boxes.clear();

	const auto add_box = [this](LocalVector<float> &r_boxes) {
		const uint32_t at = r_boxes.size();
		r_boxes.resize(at + 2 * stride);
		for (int i = 0; i < stride; i++) {
			r_boxes[at + i] = FLT_MAX;
			r_boxes[at + stride + i] = -FLT_MAX;
		}
		return at;
	};

	// Neighbouring rows are neighbouring moments of one movement, so runs of them make tight boxes.
	for (uint32_t c = 0; c < clips.size(); c++) {
		const Clip &clip = clips[c];
		for (int i = 0; i < clip.row_count; i++) {
			row_clips[clip.first_row + i] = c;
		}
		constexpr int BRANCH_ROWS = LEAF_ROWS * BRANCH_LEAVES;
		for (int start = 0; start < clip.entry_count; start += BRANCH_ROWS) {
			Box branch;
			branch.first_row = clip.first_row + start;
			branch.row_count = MIN(BRANCH_ROWS, clip.entry_count - start);
			branch.first_leaf = leaves.size();
			branch.tags = clip.tags;
			const uint32_t branch_at = add_box(branch_boxes);
			for (int i = 0; i < branch.row_count; i += LEAF_ROWS) {
				Box leaf;
				leaf.first_row = branch.first_row + i;
				leaf.row_count = MIN(LEAF_ROWS, branch.row_count - i);
				leaf.tags = clip.tags;
				const uint32_t leaf_at = add_box(leaf_boxes);
				for (int r = 0; r < leaf.row_count; r++) {
					const float *row = get_row(leaf.first_row + r);
					for (int d = 0; d < stride; d++) {
						leaf_boxes[leaf_at + d] = MIN(leaf_boxes[leaf_at + d], row[d]);
						leaf_boxes[leaf_at + stride + d] = MAX(leaf_boxes[leaf_at + stride + d], row[d]);
					}
				}
				for (int d = 0; d < stride; d++) {
					branch_boxes[branch_at + d] = MIN(branch_boxes[branch_at + d], leaf_boxes[leaf_at + d]);
					branch_boxes[branch_at + stride + d] = MAX(branch_boxes[branch_at + stride + d], leaf_boxes[leaf_at + stride + d]);
				}
				leaves.push_back(leaf);
			}
			branch.leaf_count = leaves.size() - branch.first_leaf;
			branches.push_back(branch);
		}
	}
}

MotionDatabaseData::SearchResult MotionDatabaseData::search(const float *p_query, uint32_t p_required, uint32_t p_excluded, float p_limit, SearchScratch &r_scratch) const {
	SearchResult best;
	best.cost = p_limit;
	r_scratch.rows_tested = 0;
	r_scratch.bounds.resize(branches.size());

	// The nearest branch first: it usually holds a row good enough to skip nearly all others.
	int nearest = -1;
	for (uint32_t b = 0; b < branches.size(); b++) {
		const uint32_t tags = branches[b].tags;
		if ((tags & p_required) != p_required || (tags & p_excluded)) {
			r_scratch.bounds[b] = FLT_MAX;
			continue;
		}
		r_scratch.bounds[b] = box_cost(p_query, &branch_boxes[b * 2 * stride], stride);
		if (nearest < 0 || r_scratch.bounds[b] < r_scratch.bounds[nearest]) {
			nearest = b;
		}
	}
	if (nearest < 0) {
		best.cost = FLT_MAX;
		return best;
	}

	const auto visit = [&](uint32_t p_branch) {
		const Box &branch = branches[p_branch];
		for (int l = branch.first_leaf; l < branch.first_leaf + branch.leaf_count; l++) {
			if (box_cost(p_query, &leaf_boxes[(size_t)l * 2 * stride], stride) > best.cost) {
				continue;
			}
			const Box &leaf = leaves[l];
			r_scratch.rows_tested += leaf.row_count;
			for (int r = leaf.first_row; r < leaf.first_row + leaf.row_count; r++) {
				const float cost = row_cost(p_query, get_row(r), stride);
				if (cost < best.cost || (cost == best.cost && r < best.row)) {
					best.cost = cost;
					best.row = r;
				}
			}
		}
	};

	visit(nearest);
	for (uint32_t b = 0; b < branches.size(); b++) {
		if ((int)b != nearest && r_scratch.bounds[b] <= best.cost && r_scratch.bounds[b] != FLT_MAX) {
			visit(b);
		}
	}
	if (best.row < 0) {
		best.cost = FLT_MAX;
	}
	return best;
}

MotionDatabaseData::SearchResult MotionDatabaseData::search_brute_force(const float *p_query, uint32_t p_required, uint32_t p_excluded, float p_limit) const {
	SearchResult best;
	best.cost = p_limit;
	for (const Clip &clip : clips) {
		if ((clip.tags & p_required) != p_required || (clip.tags & p_excluded)) {
			continue;
		}
		for (int r = clip.first_row; r < clip.first_row + clip.entry_count; r++) {
			const float cost = row_cost(p_query, get_row(r), stride);
			if (cost < best.cost) {
				best.cost = cost;
				best.row = r;
			}
		}
	}
	if (best.row < 0) {
		best.cost = FLT_MAX;
	}
	return best;
}

uint32_t MotionDatabaseData::get_tag_mask(const PackedStringArray &p_tags, bool &r_unknown) const {
	uint32_t mask = 0;
	r_unknown = false;
	for (const String &tag : p_tags) {
		const int64_t at = tag_names.find(tag);
		if (at < 0) {
			r_unknown = true;
		} else {
			mask |= 1u << at;
		}
	}
	return mask;
}

int MotionDatabaseData::time_to_row(const Clip &p_clip, float p_time) const {
	int frame = Math::floor(p_time / p_clip.step + 0.5f);
	if (p_clip.loop) {
		frame = Math::posmod(frame, p_clip.row_count);
	}
	return p_clip.first_row + CLAMP(frame, 0, p_clip.row_count - 1);
}

MotionPlanar MotionDatabaseData::sample_root(const Clip &p_clip, float p_time) const {
	const int last = p_clip.loop ? p_clip.row_count : p_clip.row_count - 1;
	const MotionPlanar *frames = &root[p_clip.first_root];
	MotionPlanar before;
	float time = p_time;
	if (p_clip.loop) {
		int turns = Math::floor(p_time / p_clip.length);
		time = p_time - turns * p_clip.length;
		const MotionPlanar one = frames[0].relative(frames[last]);
		const MotionPlanar step = turns < 0 ? one.relative(MotionPlanar()) : one;
		for (int i = Math::abs(turns); i > 0; i--) {
			before = before.compose(step);
		}
		// "before" is measured from the first frame.
		before = frames[0].compose(before).compose(frames[0].relative(MotionPlanar()));
	}
	const float at = CLAMP(time / p_clip.step, 0.0f, (float)last);
	const int from = MIN((int)at, last);
	const int to = MIN(from + 1, last);
	const float weight = at - from;
	MotionPlanar frame;
	frame.position = frames[from].position.lerp(frames[to].position, weight);
	frame.yaw = frames[from].yaw + MotionPlanar::wrap(frames[to].yaw - frames[from].yaw) * weight;
	return p_clip.loop ? before.compose(frame) : frame;
}

bool MotionDatabaseData::bind_tracks(const Ref<AnimationLibrary> &p_library) {
	tracks_bound = false;
	bone_names.clear();
	clip_tracks.clear();
	ERR_FAIL_COND_V_MSG(p_library.is_null(), false, "A MotionDatabase needs its animation library to play.");

	HashMap<StringName, int> indices;
	clip_tracks.resize(clips.size());
	for (uint32_t c = 0; c < clips.size(); c++) {
		ERR_FAIL_COND_V_MSG(!p_library->has_animation(clips[c].name), false, vformat("The animation \"%s\" is gone from the MotionDatabase's library. Build the database again.", clips[c].name));
		ClipTracks &tracks = clip_tracks[c];
		tracks.animation = p_library->get_animation(clips[c].name);
		for (int t = 0; t < tracks.animation->get_track_count(); t++) {
			const Animation::TrackType type = tracks.animation->track_get_type(t);
			const NodePath path = tracks.animation->track_get_path(t);
			if ((type != Animation::TYPE_ROTATION_3D && type != Animation::TYPE_POSITION_3D) || path.get_subname_count() != 1 || !tracks.animation->track_is_enabled(t)) {
				continue;
			}
			const StringName bone = path.get_subname(0);
			if (!indices.has(bone)) {
				indices.insert(bone, bone_names.size());
				bone_names.push_back(bone);
			}
			const uint32_t index = indices[bone];
			LocalVector<int> &list = type == Animation::TYPE_ROTATION_3D ? tracks.rotation : tracks.position;
			while (list.size() <= index) {
				list.push_back(-1);
			}
			list[index] = t;
		}
	}
	for (ClipTracks &tracks : clip_tracks) {
		while (tracks.rotation.size() < bone_names.size()) {
			tracks.rotation.push_back(-1);
		}
		while (tracks.position.size() < bone_names.size()) {
			tracks.position.push_back(-1);
		}
	}
	tracks_bound = true;
	return true;
}

int64_t MotionDatabaseData::get_memory_usage() const {
	int64_t bytes = sizeof(MotionDatabaseData);
	bytes += (int64_t)features.size() * sizeof(float) + contacts.size() + (int64_t)row_clips.size() * sizeof(int) + (int64_t)root.size() * sizeof(MotionPlanar);
	bytes += ((int64_t)leaves.size() + branches.size()) * sizeof(Box) + ((int64_t)leaf_boxes.size() + branch_boxes.size()) * sizeof(float);
	bytes += (int64_t)clips.size() * sizeof(Clip) + ((int64_t)mean.size() + scale.size()) * sizeof(float);
	for (const ClipTracks &tracks : clip_tracks) {
		bytes += sizeof(ClipTracks) + ((int64_t)tracks.rotation.size() + tracks.position.size()) * sizeof(int);
	}
	return bytes;
}

/* ---- The saved form ---- */

namespace {

constexpr uint32_t MOTION_MAGIC = 0x42444d47; // "GMDB"
constexpr uint32_t MOTION_VERSION = 1;

struct MotionWriter {
	Vector<uint8_t> bytes;

	uint8_t *grow(int64_t p_size) {
		const int64_t at = bytes.size();
		bytes.resize(at + p_size);
		return bytes.ptrw() + at;
	}
	void u32(uint32_t p_value) { encode_uint32(p_value, grow(4)); }
	void f32(float p_value) { encode_float(p_value, grow(4)); }
	void text(const String &p_text) {
		const CharString utf8 = p_text.utf8();
		u32(utf8.length());
		if (utf8.length()) {
			memcpy(grow(utf8.length()), utf8.get_data(), utf8.length());
		}
	}
	void texts(const LocalVector<String> &p_texts) {
		u32(p_texts.size());
		for (const String &E : p_texts) {
			text(E);
		}
	}
};

struct MotionReader {
	const uint8_t *bytes = nullptr;
	int64_t size = 0;
	int64_t at = 0;
	bool failed = false;

	const uint8_t *take(int64_t p_size) {
		if (failed || p_size < 0 || p_size > size - at) {
			failed = true;
			return nullptr;
		}
		const uint8_t *from = bytes + at;
		at += p_size;
		return from;
	}
	uint32_t u32() {
		const uint8_t *from = take(4);
		return from ? decode_uint32(from) : 0;
	}
	float f32() {
		const uint8_t *from = take(4);
		const float value = from ? decode_float(from) : 0.0f;
		if (!Math::is_finite(value)) {
			failed = true;
			return 0.0f;
		}
		return value;
	}
	// A count of things that take at least p_least bytes each: a broken file can not ask for more than it holds.
	int count(int p_least) {
		const uint32_t value = u32();
		if (failed || (int64_t)value * p_least > size - at) {
			failed = true;
			return 0;
		}
		return value;
	}
	String text() {
		const int length = count(1);
		const uint8_t *from = take(length);
		return from ? String::utf8((const char *)from, length) : String();
	}
	void texts(LocalVector<String> &r_texts) {
		r_texts.resize(count(4));
		for (String &E : r_texts) {
			E = text();
		}
	}
};

} // namespace

Vector<uint8_t> MotionDatabaseData::encode() const {
	MotionWriter w;
	w.u32(MOTION_MAGIC);
	w.u32(MOTION_VERSION);
	w.f32(sample_rate);
	w.f32(forward.x);
	w.f32(forward.y);
	w.text(hip_name);
	w.texts(foot_names);
	w.texts(toe_names);
	w.texts(tag_names);
	w.u32(times.size());
	for (float time : times) {
		w.f32(time);
	}
	w.u32(clips.size());
	for (const Clip &clip : clips) {
		w.text(clip.name);
		w.u32(clip.row_count);
		w.u32(clip.entry_count);
		w.f32(clip.length);
		w.f32(clip.step);
		w.u32(clip.loop);
		w.u32(clip.tags);
	}

	// Features take 16 bits, one dimension after the other: neighbours are alike, so the file compresses well.
	w.u32(row_count);
	w.u32(dimensions);
	for (int d = 0; d < dimensions; d++) {
		float lowest = FLT_MAX;
		float highest = -FLT_MAX;
		for (int r = 0; r < row_count; r++) {
			lowest = MIN(lowest, get_row(r)[d]);
			highest = MAX(highest, get_row(r)[d]);
		}
		const float step = (highest - lowest) / 65535.0f;
		w.f32(mean[d]);
		w.f32(scale[d]);
		w.f32(lowest);
		w.f32(step);
		uint8_t *to = w.grow((int64_t)row_count * 2);
		for (int r = 0; r < row_count; r++) {
			encode_uint16(step > 0.0f ? CLAMP((int)Math::round((get_row(r)[d] - lowest) / step), 0, 65535) : 0, to + (int64_t)r * 2);
		}
	}
	memcpy(w.grow(row_count), contacts.ptr(), row_count);
	w.u32(root.size());
	uint8_t *to = w.grow((int64_t)root.size() * 12);
	for (const MotionPlanar &E : root) {
		encode_float(E.position.x, to);
		encode_float(E.position.y, to + 4);
		encode_float(E.yaw, to + 8);
		to += 12;
	}
	return w.bytes;
}

Ref<MotionDatabaseData> MotionDatabaseData::decode(const Vector<uint8_t> &p_bytes) {
	MotionReader in;
	in.bytes = p_bytes.ptr();
	in.size = p_bytes.size();
	ERR_FAIL_COND_V_MSG(in.u32() != MOTION_MAGIC, Ref<MotionDatabaseData>(), "Not motion database data.");
	ERR_FAIL_COND_V_MSG(in.u32() != MOTION_VERSION, Ref<MotionDatabaseData>(), "The motion database was saved by another version of the engine. Build it again.");

	Ref<MotionDatabaseData> data;
	data.instantiate();
	data->sample_rate = in.f32();
	data->forward.x = in.f32();
	data->forward.y = in.f32();
	data->hip_name = in.text();
	in.texts(data->foot_names);
	in.texts(data->toe_names);
	in.texts(data->tag_names);
	data->times.resize(in.count(4));
	for (float &time : data->times) {
		time = in.f32();
	}
	data->clips.resize(in.count(28));
	int64_t rows = 0;
	int64_t roots = 0;
	for (Clip &clip : data->clips) {
		clip.name = in.text();
		clip.row_count = in.u32();
		clip.entry_count = in.u32();
		clip.length = in.f32();
		clip.step = in.f32();
		clip.loop = in.u32();
		clip.tags = in.u32();
		if (clip.row_count < 1 || clip.entry_count < 1 || clip.entry_count > clip.row_count || clip.step <= 0.0f || clip.length <= 0.0f) {
			in.failed = true;
			break;
		}
		clip.first_row = rows;
		clip.first_root = roots;
		rows += clip.row_count;
		roots += clip.row_count + (clip.loop ? 1 : 0);
		if (rows > p_bytes.size()) {
			in.failed = true;
			break;
		}
	}
	data->row_count = in.count(1);
	data->dimensions = in.count(4);
	const int feet = data->foot_names.size();
	const int expected = (int)data->times.size() * 4 + feet * 6 + 3;
	ERR_FAIL_COND_V_MSG(in.failed || data->row_count != rows || rows == 0 || data->dimensions != expected || data->times.size() > MAX_TIMES || feet > MAX_FEET || (int)data->toe_names.size() != feet || data->tag_names.size() > MAX_TAGS, Ref<MotionDatabaseData>(), "The motion database is damaged. Build it again.");

	data->stride = (data->dimensions + 3) & ~3;
	data->features.resize_initialized(rows * data->stride);
	data->mean.resize_initialized(data->stride);
	data->scale.resize_initialized(data->stride);
	for (int d = 0; d < data->dimensions && !in.failed; d++) {
		data->mean[d] = in.f32();
		data->scale[d] = in.f32();
		const float lowest = in.f32();
		const float step = in.f32();
		const uint8_t *from = in.take(rows * 2);
		if (from) {
			for (int64_t r = 0; r < rows; r++) {
				data->features[r * data->stride + d] = lowest + step * decode_uint16(from + r * 2);
			}
		}
	}
	const uint8_t *contact_bytes = in.take(rows);
	const int root_count = in.count(12);
	const uint8_t *from = in.take((int64_t)root_count * 12);
	ERR_FAIL_COND_V_MSG(in.failed || root_count != roots, Ref<MotionDatabaseData>(), "The motion database is damaged. Build it again.");
	data->contacts.resize(rows);
	memcpy(data->contacts.ptr(), contact_bytes, rows);
	data->root.resize(root_count);
	for (MotionPlanar &E : data->root) {
		E.position = Vector2(decode_float(from), decode_float(from + 4));
		E.yaw = decode_float(from + 8);
		from += 12;
	}
	data->finish();
	return data;
}

/* ---- Building ---- */

Error MotionDatabase::_make_job(const Skeleton3D *p_skeleton, BuildJob &r_job) const {
	ERR_FAIL_COND_V_MSG(animation_library.is_null(), ERR_UNCONFIGURED, "A MotionDatabase needs an animation library to build from.");
	ERR_FAIL_COND_V_MSG(settings.foot_bones.is_empty() || settings.foot_bones.size() > MotionDatabaseData::MAX_FEET, ERR_INVALID_PARAMETER, vformat("A MotionDatabase needs 1 to %d foot bones.", MotionDatabaseData::MAX_FEET));
	ERR_FAIL_COND_V_MSG(!settings.toe_bones.is_empty() && settings.toe_bones.size() != settings.foot_bones.size(), ERR_INVALID_PARAMETER, "Give a MotionDatabase one toe bone for each foot bone, or none.");
	ERR_FAIL_COND_V_MSG(settings.trajectory_times.is_empty() || settings.trajectory_times.size() > MotionDatabaseData::MAX_TIMES, ERR_INVALID_PARAMETER, vformat("A MotionDatabase needs 1 to %d trajectory times.", MotionDatabaseData::MAX_TIMES));

	r_job.settings = settings;
	r_job.settings.animation_tags = settings.animation_tags.duplicate(true);
	r_job.motion_scale = p_skeleton->get_motion_scale();
	r_job.owner = get_instance_id();

	// Only the bones on the way from the wanted ones to the root matter here.
	LocalVector<int> bone_map; // Skeleton bone to job bone.
	bone_map.resize(p_skeleton->get_bone_count());
	for (int &E : bone_map) {
		E = -1;
	}
	Error error = OK;
	const auto add = [&](const StringName &p_name) {
		LocalVector<int> chain;
		for (int b = p_skeleton->find_bone(p_name); b >= 0; b = p_skeleton->get_bone_parent(b)) {
			chain.push_back(b);
		}
		if (chain.is_empty()) {
			ERR_PRINT(vformat("The skeleton has no bone \"%s\", which the MotionDatabase needs.", p_name));
			error = ERR_DOES_NOT_EXIST;
			return -1;
		}
		int parent = -1;
		for (int i = chain.size() - 1; i >= 0; i--) {
			const int bone = chain[i];
			if (bone_map[bone] < 0) {
				bone_map[bone] = r_job.bones.size();
				BuildBone added;
				added.name = p_skeleton->get_bone_name(bone);
				added.parent = parent;
				added.rest = p_skeleton->get_bone_rest(bone);
				r_job.bones.push_back(added);
			}
			parent = bone_map[bone];
		}
		return parent;
	};
	r_job.hip = add(settings.hip_bone);
	if (!settings.root_bone.is_empty()) {
		r_job.root = add(settings.root_bone);
	}
	for (int i = 0; i < settings.foot_bones.size(); i++) {
		r_job.feet.push_back(add(settings.foot_bones[i]));
		r_job.contacts.push_back(settings.toe_bones.is_empty() ? r_job.feet[i] : add(settings.toe_bones[i]));
	}
	if (error != OK) {
		return error;
	}

	LocalVector<StringName> names;
	animation_library->get_animation_list(&names);
	names.sort_custom<StringName::AlphCompare>();
	for (const StringName &animation_name : names) {
		const Ref<Animation> animation = animation_library->get_animation(animation_name);
		if (animation.is_valid() && animation->get_length() > 0.0) {
			r_job.names.push_back(animation_name);
			r_job.animations.push_back(animation);
		}
	}
	ERR_FAIL_COND_V_MSG(r_job.names.is_empty(), ERR_UNCONFIGURED, "The MotionDatabase's animation library is empty.");
	return OK;
}

void MotionDatabase::_run_job(BuildJob &r_job) {
	const Settings &config = r_job.settings;
	Ref<MotionDatabaseData> out;
	out.instantiate();
	out->sample_rate = config.sample_rate;
	out->hip_name = config.hip_bone;
	const Vector2 forward = Vector2(config.facing_direction.x, config.facing_direction.z);
	out->forward = forward.is_zero_approx() ? Vector2(0, 1) : forward.normalized();
	const float forward_yaw = MotionPlanar::direction_to_yaw(out->forward);
	for (int i = 0; i < config.foot_bones.size(); i++) {
		out->foot_names.push_back(config.foot_bones[i]);
		out->toe_names.push_back(config.toe_bones.is_empty() ? String() : config.toe_bones[i]);
	}
	for (float time : config.trajectory_times) {
		out->times.push_back(time);
	}
	const int feet = out->foot_names.size();
	const int times = out->times.size();
	out->dimensions = times * 4 + feet * 6 + 3;
	out->stride = (out->dimensions + 3) & ~3;

	// Standing at rest, the hips' own axes can point anywhere. What turns the character is the change from there.
	LocalVector<Transform3D> pose;
	pose.resize(r_job.bones.size());
	for (uint32_t b = 0; b < r_job.bones.size(); b++) {
		const BuildBone &bone = r_job.bones[b];
		pose[b] = bone.parent < 0 ? bone.rest : pose[bone.parent] * bone.rest;
	}
	const int mover = r_job.root >= 0 ? r_job.root : r_job.hip;
	const Basis mover_rest_inverse = pose[mover].basis.orthonormalized().inverse();
	LocalVector<float> rest_heights;
	for (int bone : r_job.contacts) {
		rest_heights.push_back(pose[bone].origin.y);
	}

	struct Sample {
		Vector3 hip;
		Vector2 mover;
		Vector2 facing;
		Vector3 feet[MotionDatabaseData::MAX_FEET];
		Vector3 contacts[MotionDatabaseData::MAX_FEET];
	};
	LocalVector<Sample> samples;
	LocalVector<MotionPlanar> roots;
	LocalVector<int> rotation_tracks;
	LocalVector<int> position_tracks;

	for (uint32_t c = 0; c < r_job.names.size(); c++) {
		const Ref<Animation> &animation = r_job.animations[c];
		MotionDatabaseData::Clip clip;
		clip.name = r_job.names[c];
		clip.length = animation->get_length();
		clip.loop = animation->get_loop_mode() != Animation::LOOP_NONE;
		const int steps = MAX(1, (int)Math::round(clip.length * config.sample_rate));
		clip.step = clip.length / steps;
		clip.row_count = clip.loop ? steps : steps + 1;
		clip.entry_count = clip.loop ? steps : MAX(1, clip.row_count - (int)Math::round(config.end_margin * config.sample_rate));
		clip.first_row = out->row_count;
		clip.first_root = out->root.size();
		const PackedStringArray tags = config.animation_tags.get(clip.name, config.animation_tags.get(String(clip.name), PackedStringArray()));
		for (const String &tag : tags) {
			int64_t index = out->tag_names.find(tag);
			if (index < 0) {
				if (out->tag_names.size() == MotionDatabaseData::MAX_TAGS) {
					ERR_PRINT_ONCE(vformat("A MotionDatabase can hold %d different tags. The others are left out.", MotionDatabaseData::MAX_TAGS));
					continue;
				}
				index = out->tag_names.size();
				out->tag_names.push_back(tag);
			}
			clip.tags |= 1u << index;
		}

		rotation_tracks.resize(r_job.bones.size());
		position_tracks.resize(r_job.bones.size());
		for (uint32_t b = 0; b < r_job.bones.size(); b++) {
			rotation_tracks[b] = -1;
			position_tracks[b] = -1;
		}
		for (int t = 0; t < animation->get_track_count(); t++) {
			const NodePath path = animation->track_get_path(t);
			if (path.get_subname_count() != 1 || !animation->track_is_enabled(t)) {
				continue;
			}
			for (uint32_t b = 0; b < r_job.bones.size(); b++) {
				if (r_job.bones[b].name == path.get_subname(0)) {
					if (animation->track_get_type(t) == Animation::TYPE_ROTATION_3D) {
						rotation_tracks[b] = t;
					} else if (animation->track_get_type(t) == Animation::TYPE_POSITION_3D) {
						position_tracks[b] = t;
					}
				}
			}
		}

		// The hips sway with every step. Averaged over exactly one turn of a walking or running loop the sway is gone
		// altogether. Other clips are averaged over a part of a step, which keeps their turns, starts and stops sharp.
		const bool cycle = clip.loop && clip.length <= 2.0f;
		const float smoothing = r_job.root >= 0 ? 0.0f : config.root_smoothing;
		const int half = smoothing <= 0.0f ? 0 : (cycle ? steps / 2 : (int)Math::round(smoothing * 0.5f / clip.step));

		// Sample the clip, and a stretch before and after it: one second of trajectory at the end of a walking clip
		// is a second of more walking. A loop goes on with its next turn, any other clip keeps its last speed.
		float reach = 0.0f;
		for (float time : out->times) {
			reach = MAX(reach, time);
		}
		const int root_pad = Math::ceil(reach / clip.step) + 2;
		const int pad = root_pad + half;
		samples.resize(steps + 1 + 2 * pad);
		for (int i = 0; i <= steps; i++) {
			const double time = MIN((double)i * clip.step, (double)clip.length);
			for (uint32_t b = 0; b < r_job.bones.size(); b++) {
				const BuildBone &bone = r_job.bones[b];
				Transform3D local = bone.rest;
				Quaternion rotation;
				if (rotation_tracks[b] >= 0 && animation->try_rotation_track_interpolate(rotation_tracks[b], time, &rotation) == OK) {
					local.basis = Basis(rotation);
				}
				Vector3 position;
				if (position_tracks[b] >= 0 && animation->try_position_track_interpolate(position_tracks[b], time, &position) == OK) {
					local.origin = position * r_job.motion_scale;
				}
				pose[b] = bone.parent < 0 ? local : pose[bone.parent] * local;
			}
			Sample &sample = samples[pad + i];
			sample.hip = pose[r_job.hip].origin;
			sample.mover = Vector2(pose[mover].origin.x, pose[mover].origin.z);
			const Vector3 facing = (pose[mover].basis.orthonormalized() * mover_rest_inverse).xform(Vector3(out->forward.x, 0, out->forward.y));
			sample.facing = Vector2(facing.x, facing.z);
			for (int f = 0; f < feet; f++) {
				sample.feet[f] = pose[r_job.feet[f]].origin;
				sample.contacts[f] = pose[r_job.contacts[f]].origin;
			}
		}

		const auto moved = [&](const Sample &p_sample, const MotionPlanar &p_by) {
			const Transform3D transform = p_by.to_transform();
			Sample result = p_sample;
			result.hip = transform.xform(p_sample.hip);
			result.mover = p_by.position + p_by.rotate(p_sample.mover);
			result.facing = p_by.rotate(p_sample.facing);
			for (int f = 0; f < feet; f++) {
				result.feet[f] = transform.xform(p_sample.feet[f]);
				result.contacts[f] = transform.xform(p_sample.contacts[f]);
			}
			return result;
		};
		const auto frame_of = [&](const Sample &p_sample) {
			return MotionPlanar{ p_sample.mover, MotionPlanar::direction_to_yaw(p_sample.facing) };
		};
		const Sample first = samples[pad];
		const Sample last = samples[pad + steps];
		if (clip.loop) {
			const MotionPlanar start_inverse = frame_of(first).relative(MotionPlanar());
			const MotionPlanar turn = frame_of(last).compose(start_inverse);
			const MotionPlanar turn_back = turn.relative(MotionPlanar());
			for (int i = 1; i <= pad; i++) {
				samples[pad + steps + i] = moved(samples[pad + i], turn); // Reads what it wrote when the loop is short.
			}
			for (int i = 1; i <= pad; i++) {
				samples[pad - i] = moved(samples[pad - i + steps], turn_back);
			}
		} else {
			const int span = CLAMP((int)Math::round(0.2f / clip.step), 1, steps);
			const Vector2 speed_in = (samples[pad + span].mover - first.mover) / span;
			const Vector2 speed_out = (last.mover - samples[pad + steps - span].mover) / span;
			for (int i = 1; i <= pad; i++) {
				samples[pad - i] = moved(first, { speed_in * -i, 0.0f });
				samples[pad + steps + i] = moved(last, { speed_out * i, 0.0f });
			}
		}

		roots.resize(steps + 1 + 2 * root_pad);
		for (uint32_t i = 0; i < roots.size(); i++) {
			Vector2 position;
			Vector2 facing;
			float total = 0.0f;
			for (int k = -half; k <= half; k++) {
				float weight = 0.5f + 0.5f * Math::cos((float)Math::PI * k / (half + 1));
				if (cycle && half > 0) {
					weight = steps % 2 == 0 && Math::abs(k) == half ? 0.5f : 1.0f; // Every frame of the turn once.
				}
				const Sample &sample = samples[(int)i + half + k];
				position += sample.mover * weight;
				facing += sample.facing.normalized() * weight;
				total += weight;
			}
			roots[i] = { position / total, MotionPlanar::wrap(MotionPlanar::direction_to_yaw(facing) - forward_yaw) };
		}
		const auto root_at = [&](float p_step) {
			const float at = CLAMP(p_step + root_pad, 0.0f, (float)(roots.size() - 1));
			const int from = MIN((int)at, (int)roots.size() - 2);
			const float weight = at - from;
			return MotionPlanar{ roots[from].position.lerp(roots[from + 1].position, weight), roots[from].yaw + MotionPlanar::wrap(roots[from + 1].yaw - roots[from].yaw) * weight };
		};

		for (int i = 0; i <= steps; i++) {
			if (i < clip.row_count || clip.loop) {
				out->root.push_back(roots[root_pad + i]);
			}
			if (i >= clip.row_count) {
				continue;
			}
			const uint32_t row_at = out->features.size();
			out->features.resize_initialized(row_at + out->stride);
			float *row = &out->features[row_at];
			const MotionPlanar root = roots[root_pad + i];
			for (int t = 0; t < times; t++) {
				const MotionPlanar ahead = root.relative(root_at(i + out->times[t] / clip.step));
				const Vector2 direction = MotionPlanar::yaw_to_direction(ahead.yaw + forward_yaw);
				row[out->trajectory_position_offset(t)] = ahead.position.x;
				row[out->trajectory_position_offset(t) + 1] = ahead.position.y;
				row[out->trajectory_direction_offset(t)] = direction.x;
				row[out->trajectory_direction_offset(t) + 1] = direction.y;
			}
			const Transform3D to_root = root.to_transform().affine_inverse();
			const Sample &before = samples[pad + i - 1];
			const Sample &sample = samples[pad + i];
			const Sample &after = samples[pad + i + 1];
			const float per_second = 0.5f / clip.step;
			const auto put = [&](int p_offset, const Vector3 &p_value) {
				row[p_offset] = p_value.x;
				row[p_offset + 1] = p_value.y;
				row[p_offset + 2] = p_value.z;
			};
			for (int f = 0; f < feet; f++) {
				put(out->foot_position_offset(f), to_root.xform(sample.feet[f]));
				put(out->foot_velocity_offset(f), to_root.basis.xform((after.feet[f] - before.feet[f]) * per_second));
			}
			put(out->hip_velocity_offset(), to_root.basis.xform((after.hip - before.hip) * per_second));

			uint8_t contact = 0;
			for (int f = 0; f < feet; f++) {
				const float speed = ((after.contacts[f] - before.contacts[f]) * per_second).length();
				if (speed <= config.contact_speed && sample.contacts[f].y <= rest_heights[f] + config.contact_height) {
					contact |= 1 << f;
				}
			}
			out->contacts.push_back(contact);
		}

		// Drop flickers: a contact, or a gap in one, shorter than 0.1 seconds.
		const int shortest = MAX(1, (int)Math::round(0.1f / clip.step));
		for (int f = 0; f < feet; f++) {
			for (int pass = 0; pass < 2; pass++) {
				const bool drop = pass == 1; // Fill the gaps first.
				const auto get_contact = [&](int p_frame) {
					const int frame = clip.loop ? Math::posmod(p_frame, clip.row_count) : CLAMP(p_frame, 0, clip.row_count - 1);
					return bool(out->contacts[clip.first_row + frame] & (1 << f));
				};
				for (int i = 0; i < clip.row_count; i++) {
					if (get_contact(i) != drop || get_contact(i - 1) == drop) {
						continue; // Not the start of a run.
					}
					int length = 1;
					while (length < clip.row_count && get_contact(i + length) == drop) {
						length++;
					}
					if (length >= shortest || (!clip.loop && i + length >= clip.row_count)) {
						continue;
					}
					for (int k = i; k < i + length; k++) {
						out->contacts[clip.first_row + Math::posmod(k, clip.row_count)] ^= 1 << f;
					}
				}
			}
		}

		out->row_count += clip.row_count;
		out->clips.push_back(clip);
	}

	// Centre each dimension, and divide each group of them by its spread, so that metres, metres per second and
	// directions can be added up and the weights mean what they say.
	out->mean.resize_initialized(out->stride);
	out->scale.resize_initialized(out->stride);
	const auto normalize_group = [&](int p_first, int p_count, float p_weight) {
		double variance = 0.0;
		for (int d = p_first; d < p_first + p_count; d++) {
			double sum = 0.0;
			for (int r = 0; r < out->row_count; r++) {
				sum += out->get_row(r)[d];
			}
			const double mean = sum / out->row_count;
			double squares = 0.0;
			for (int r = 0; r < out->row_count; r++) {
				squares += Math::pow(out->get_row(r)[d] - mean, 2.0);
			}
			out->mean[d] = mean;
			variance += squares / out->row_count / p_count;
		}
		for (int d = p_first; d < p_first + p_count; d++) {
			out->scale[d] = p_weight / MAX(Math::sqrt(variance), 0.01);
			for (int r = 0; r < out->row_count; r++) {
				float &value = out->features[r * out->stride + d];
				value = (value - out->mean[d]) * out->scale[d];
			}
		}
	};
	for (int t = 0; t < times; t++) {
		normalize_group(out->trajectory_position_offset(t), 2, config.trajectory_position_weight);
		normalize_group(out->trajectory_direction_offset(t), 2, config.trajectory_direction_weight);
	}
	for (int f = 0; f < feet; f++) {
		normalize_group(out->foot_position_offset(f), 3, config.foot_position_weight);
		normalize_group(out->foot_velocity_offset(f), 3, config.foot_velocity_weight);
	}
	normalize_group(out->hip_velocity_offset(), 3, config.hip_velocity_weight);

	// Through the saved form, so that a loaded database gives the very same answers as a fresh one.
	r_job.result = MotionDatabaseData::decode(out->encode());
	r_job.error = r_job.result.is_valid() ? OK : ERR_BUG;
}

void MotionDatabase::_run_job_task(void *p_job) {
	BuildJob *build_job = (BuildJob *)p_job;
	_run_job(*build_job);
	MotionDatabase *owner = ObjectDB::get_instance<MotionDatabase>(build_job->owner);
	if (owner) { // Always there: its destructor waits for this task.
		callable_mp(owner, &MotionDatabase::_job_done).call_deferred();
	}
}

void MotionDatabase::_job_done() {
	if (!job) {
		return; // Taken already by wait_for_build().
	}
	if (!WorkerThreadPool::get_singleton()->is_task_completed(job_task)) {
		// Called by an earlier build's message, or a moment before the task is marked as done.
		callable_mp(this, &MotionDatabase::_job_done).call_deferred();
		return;
	}
	wait_for_build();
}

Error MotionDatabase::wait_for_build() {
	if (!job) {
		return OK;
	}
	WorkerThreadPool::get_singleton()->wait_for_task_completion(job_task);
	BuildJob *done = job;
	job = nullptr;
	job_task = WorkerThreadPool::INVALID_TASK_ID;
	const Error error = done->error;
	if (error == OK) {
		_set_result(done->result);
	}
	memdelete(done);
	emit_signal(SNAME("build_finished"), error);
	return error;
}

void MotionDatabase::_set_result(const Ref<MotionDatabaseData> &p_result) {
	data = p_result;
	emit_changed();
}

Error MotionDatabase::build(RequiredParam<Skeleton3D> rp_skeleton) {
	EXTRACT_PARAM_OR_FAIL_V(skeleton, rp_skeleton, ERR_INVALID_PARAMETER);
	ERR_FAIL_COND_V_MSG(job, ERR_BUSY, "The MotionDatabase is being built already.");
	BuildJob now;
	const Error error = _make_job(skeleton, now);
	if (error != OK) {
		return error;
	}
	_run_job(now);
	if (now.error == OK) {
		_set_result(now.result);
	}
	return now.error;
}

Error MotionDatabase::build_threaded(RequiredParam<Skeleton3D> rp_skeleton) {
	EXTRACT_PARAM_OR_FAIL_V(skeleton, rp_skeleton, ERR_INVALID_PARAMETER);
	ERR_FAIL_COND_V_MSG(job, ERR_BUSY, "The MotionDatabase is being built already.");
	BuildJob *made = memnew(BuildJob);
	const Error error = _make_job(skeleton, *made);
	if (error != OK) {
		memdelete(made);
		return error;
	}
	job = made;
	job_task = WorkerThreadPool::get_singleton()->add_native_task(&MotionDatabase::_run_job_task, made, false, SNAME("MotionDatabaseBuild"));
	return OK;
}

void MotionDatabase::clear() {
	wait_for_build();
	data.unref();
	emit_changed();
}

MotionDatabase::~MotionDatabase() {
	if (job) {
		WorkerThreadPool::get_singleton()->wait_for_task_completion(job_task);
		memdelete(job);
		job = nullptr;
	}
}

/* ---- MotionDatabase ---- */

Ref<MotionDatabaseData> MotionDatabase::get_runtime_data() const {
	if (data.is_null()) {
		return data;
	}
	if (!data->tracks_bound && !data->bind_tracks(animation_library)) {
		data.unref(); // Say it once, not every frame.
	}
	return data;
}

void MotionDatabase::_set_data(const Vector<uint8_t> &p_data) {
	data = p_data.is_empty() ? Ref<MotionDatabaseData>() : MotionDatabaseData::decode(p_data);
}

Vector<uint8_t> MotionDatabase::_get_data() const {
	return data.is_valid() ? data->encode() : Vector<uint8_t>();
}

int MotionDatabase::get_frame_count() const {
	return data.is_valid() ? data->row_count : 0;
}

int MotionDatabase::get_feature_count() const {
	return data.is_valid() ? data->dimensions : 0;
}

float MotionDatabase::get_duration() const {
	float total = 0.0f;
	if (data.is_valid()) {
		for (const MotionDatabaseData::Clip &clip : data->clips) {
			total += clip.length;
		}
	}
	return total;
}

int64_t MotionDatabase::get_memory_usage() const {
	return data.is_valid() ? data->get_memory_usage() : 0;
}

StringName MotionDatabase::get_frame_animation(int p_frame) const {
	ERR_FAIL_INDEX_V(p_frame, get_frame_count(), StringName());
	return data->clips[data->row_clips[p_frame]].name;
}

float MotionDatabase::get_frame_time(int p_frame) const {
	ERR_FAIL_INDEX_V(p_frame, get_frame_count(), 0.0f);
	const MotionDatabaseData::Clip &clip = data->clips[data->row_clips[p_frame]];
	return (p_frame - clip.first_row) * clip.step;
}

int MotionDatabase::get_frame_contacts(int p_frame) const {
	ERR_FAIL_INDEX_V(p_frame, get_frame_count(), 0);
	return data->contacts[p_frame];
}

PackedFloat32Array MotionDatabase::get_frame_features(int p_frame) const {
	PackedFloat32Array result;
	ERR_FAIL_INDEX_V(p_frame, get_frame_count(), result);
	result.resize(data->dimensions);
	memcpy(result.ptrw(), data->get_row(p_frame), data->dimensions * sizeof(float));
	return result;
}

Dictionary MotionDatabase::find_pose(const PackedFloat32Array &p_features, const PackedStringArray &p_required_tags, const PackedStringArray &p_excluded_tags, bool p_brute_force) const {
	Dictionary result;
	ERR_FAIL_COND_V_MSG(data.is_null(), result, "Build the MotionDatabase before searching it.");
	ERR_FAIL_COND_V_MSG(p_features.size() != data->dimensions, result, vformat("Expected %d features, got %d.", data->dimensions, p_features.size()));
	float query[MotionDatabaseData::MAX_STRIDE] = {};
	memcpy(query, p_features.ptr(), p_features.size() * sizeof(float));
	bool unknown;
	bool ignored;
	const uint32_t required = data->get_tag_mask(p_required_tags, unknown);
	const uint32_t excluded = data->get_tag_mask(p_excluded_tags, ignored);
	if (unknown) {
		return result; // No frame has a tag that is not there.
	}
	MotionDatabaseData::SearchScratch scratch;
	const MotionDatabaseData::SearchResult found = p_brute_force ? data->search_brute_force(query, required, excluded, FLT_MAX) : data->search(query, required, excluded, FLT_MAX, scratch);
	if (found.row >= 0) {
		result["frame"] = found.row;
		result["animation"] = get_frame_animation(found.row);
		result["time"] = get_frame_time(found.row);
		result["cost"] = found.cost;
	}
	return result;
}

void MotionDatabase::set_animation_library(const Ref<AnimationLibrary> &p_library) {
	if (animation_library == p_library) {
		return;
	}
	animation_library = p_library;
	if (data.is_valid()) {
		data->tracks_bound = false;
	}
	emit_changed();
}

void MotionDatabase::set_hip_bone(const StringName &p_name) {
	settings.hip_bone = p_name;
	emit_changed();
}

void MotionDatabase::set_root_bone(const StringName &p_name) {
	settings.root_bone = p_name;
	emit_changed();
}

void MotionDatabase::set_foot_bones(const PackedStringArray &p_names) {
	settings.foot_bones = p_names;
	emit_changed();
}

void MotionDatabase::set_toe_bones(const PackedStringArray &p_names) {
	settings.toe_bones = p_names;
	emit_changed();
}

void MotionDatabase::set_facing_direction(const Vector3 &p_direction) {
	ERR_FAIL_COND_MSG(Vector2(p_direction.x, p_direction.z).is_zero_approx(), "The facing direction can not point straight up or down.");
	settings.facing_direction = p_direction;
	emit_changed();
}

void MotionDatabase::set_sample_rate(float p_rate) {
	settings.sample_rate = CLAMP(p_rate, 5.0f, 240.0f);
	emit_changed();
}

void MotionDatabase::set_trajectory_times(const PackedFloat32Array &p_times) {
	PackedFloat32Array times;
	for (float time : p_times) {
		times.push_back(CLAMP(time, 0.05f, 5.0f));
	}
	settings.trajectory_times = times;
	emit_changed();
}

#define MOTION_SETTER(m_name, m_lowest, m_highest) \
	void MotionDatabase::set_##m_name(float p_value) { \
		settings.m_name = CLAMP(p_value, m_lowest, m_highest); \
		emit_changed(); \
	}

MOTION_SETTER(trajectory_position_weight, 0.0f, 100.0f)
MOTION_SETTER(trajectory_direction_weight, 0.0f, 100.0f)
MOTION_SETTER(foot_position_weight, 0.0f, 100.0f)
MOTION_SETTER(foot_velocity_weight, 0.0f, 100.0f)
MOTION_SETTER(hip_velocity_weight, 0.0f, 100.0f)
MOTION_SETTER(root_smoothing, 0.0f, 2.0f)
MOTION_SETTER(contact_speed, 0.0f, 10.0f)
MOTION_SETTER(contact_height, 0.0f, 10.0f)
MOTION_SETTER(end_margin, 0.0f, 5.0f)

#undef MOTION_SETTER

void MotionDatabase::set_animation_tags(const Dictionary &p_tags) {
	settings.animation_tags = p_tags;
	emit_changed();
}

void MotionDatabase::_bind_methods() {
	ClassDB::bind_method(D_METHOD("build", "skeleton"), &MotionDatabase::build);
	ClassDB::bind_method(D_METHOD("build_threaded", "skeleton"), &MotionDatabase::build_threaded);
	ClassDB::bind_method(D_METHOD("is_building"), &MotionDatabase::is_building);
	ClassDB::bind_method(D_METHOD("wait_for_build"), &MotionDatabase::wait_for_build);
	ClassDB::bind_method(D_METHOD("is_built"), &MotionDatabase::is_built);
	ClassDB::bind_method(D_METHOD("clear"), &MotionDatabase::clear);
	ClassDB::bind_method(D_METHOD("get_frame_count"), &MotionDatabase::get_frame_count);
	ClassDB::bind_method(D_METHOD("get_feature_count"), &MotionDatabase::get_feature_count);
	ClassDB::bind_method(D_METHOD("get_duration"), &MotionDatabase::get_duration);
	ClassDB::bind_method(D_METHOD("get_memory_usage"), &MotionDatabase::get_memory_usage);
	ClassDB::bind_method(D_METHOD("get_frame_animation", "frame"), &MotionDatabase::get_frame_animation);
	ClassDB::bind_method(D_METHOD("get_frame_time", "frame"), &MotionDatabase::get_frame_time);
	ClassDB::bind_method(D_METHOD("get_frame_contacts", "frame"), &MotionDatabase::get_frame_contacts);
	ClassDB::bind_method(D_METHOD("get_frame_features", "frame"), &MotionDatabase::get_frame_features);
	ClassDB::bind_method(D_METHOD("find_pose", "features", "required_tags", "excluded_tags", "brute_force"), &MotionDatabase::find_pose, DEFVAL(PackedStringArray()), DEFVAL(PackedStringArray()), DEFVAL(false));
	ClassDB::bind_method(D_METHOD("_set_data", "data"), &MotionDatabase::_set_data);
	ClassDB::bind_method(D_METHOD("_get_data"), &MotionDatabase::_get_data);

#define MOTION_BIND(m_name, m_argument) \
	ClassDB::bind_method(D_METHOD("set_" #m_name, m_argument), &MotionDatabase::set_##m_name); \
	ClassDB::bind_method(D_METHOD("get_" #m_name), &MotionDatabase::get_##m_name);

	MOTION_BIND(animation_library, "library")
	MOTION_BIND(animation_tags, "tags")
	MOTION_BIND(hip_bone, "bone_name")
	MOTION_BIND(root_bone, "bone_name")
	MOTION_BIND(foot_bones, "bone_names")
	MOTION_BIND(toe_bones, "bone_names")
	MOTION_BIND(facing_direction, "direction")
	MOTION_BIND(sample_rate, "rate")
	MOTION_BIND(trajectory_times, "seconds")
	MOTION_BIND(root_smoothing, "seconds")
	MOTION_BIND(contact_speed, "speed")
	MOTION_BIND(contact_height, "height")
	MOTION_BIND(end_margin, "seconds")
	MOTION_BIND(trajectory_position_weight, "weight")
	MOTION_BIND(trajectory_direction_weight, "weight")
	MOTION_BIND(foot_position_weight, "weight")
	MOTION_BIND(foot_velocity_weight, "weight")
	MOTION_BIND(hip_velocity_weight, "weight")
#undef MOTION_BIND

	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "animation_library", PROPERTY_HINT_RESOURCE_TYPE, AnimationLibrary::get_class_static()), "set_animation_library", "get_animation_library");
	ADD_PROPERTY(PropertyInfo(Variant::DICTIONARY, "animation_tags"), "set_animation_tags", "get_animation_tags");
	ADD_GROUP("Skeleton", "");
	ADD_PROPERTY(PropertyInfo(Variant::STRING_NAME, "hip_bone"), "set_hip_bone", "get_hip_bone");
	ADD_PROPERTY(PropertyInfo(Variant::STRING_NAME, "root_bone"), "set_root_bone", "get_root_bone");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_STRING_ARRAY, "foot_bones"), "set_foot_bones", "get_foot_bones");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_STRING_ARRAY, "toe_bones"), "set_toe_bones", "get_toe_bones");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "facing_direction"), "set_facing_direction", "get_facing_direction");
	ADD_GROUP("Sampling", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "sample_rate", PROPERTY_HINT_RANGE, "5,240,1,suffix:Hz"), "set_sample_rate", "get_sample_rate");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_FLOAT32_ARRAY, "trajectory_times"), "set_trajectory_times", "get_trajectory_times");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "root_smoothing", PROPERTY_HINT_RANGE, "0,2,0.01,suffix:s"), "set_root_smoothing", "get_root_smoothing");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "contact_speed", PROPERTY_HINT_RANGE, "0,10,0.01,suffix:m/s"), "set_contact_speed", "get_contact_speed");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "contact_height", PROPERTY_HINT_RANGE, "0,10,0.001,suffix:m"), "set_contact_height", "get_contact_height");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "end_margin", PROPERTY_HINT_RANGE, "0,5,0.01,suffix:s"), "set_end_margin", "get_end_margin");
	ADD_GROUP("Weights", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "trajectory_position_weight", PROPERTY_HINT_RANGE, "0,10,0.01,or_greater"), "set_trajectory_position_weight", "get_trajectory_position_weight");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "trajectory_direction_weight", PROPERTY_HINT_RANGE, "0,10,0.01,or_greater"), "set_trajectory_direction_weight", "get_trajectory_direction_weight");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "foot_position_weight", PROPERTY_HINT_RANGE, "0,10,0.01,or_greater"), "set_foot_position_weight", "get_foot_position_weight");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "foot_velocity_weight", PROPERTY_HINT_RANGE, "0,10,0.01,or_greater"), "set_foot_velocity_weight", "get_foot_velocity_weight");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "hip_velocity_weight", PROPERTY_HINT_RANGE, "0,10,0.01,or_greater"), "set_hip_velocity_weight", "get_hip_velocity_weight");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_BYTE_ARRAY, "_data", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR | PROPERTY_USAGE_INTERNAL), "_set_data", "_get_data");

	ADD_SIGNAL(MethodInfo("build_finished", PropertyInfo(Variant::INT, "error")));
}
