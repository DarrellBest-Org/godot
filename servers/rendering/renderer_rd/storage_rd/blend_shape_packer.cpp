/**************************************************************************/
/*  blend_shape_packer.cpp                                                */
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

#include "blend_shape_packer.h"

#include "core/templates/local_vector.h"

using namespace RendererRD;

namespace {

const uint32_t MAX_RECORD_WORDS = 8; // More than any layout has: 3 for the position, 1 for the normal, 1 for the tangent.

// The words of one vertex, in data laid out as in SurfaceData.
struct Record {
	uint32_t words[MAX_RECORD_WORDS] = {};

	void read(const BlendShapePacker::Layout &p_layout, const uint32_t *p_data, uint32_t p_vertex) {
		const uint32_t *position = p_data + uint64_t(p_vertex) * p_layout.position_words;
		for (uint32_t i = 0; i < p_layout.position_words; i++) {
			words[i] = position[i];
		}
		const uint32_t *normal = p_data + uint64_t(p_layout.vertex_count) * p_layout.position_words + uint64_t(p_vertex) * p_layout.normal_words;
		for (uint32_t i = 0; i < p_layout.normal_words; i++) {
			words[p_layout.position_words + i] = normal[i];
		}
	}

	void write(const BlendShapePacker::Layout &p_layout, uint32_t *p_data, uint32_t p_vertex) const {
		uint32_t *position = p_data + uint64_t(p_vertex) * p_layout.position_words;
		for (uint32_t i = 0; i < p_layout.position_words; i++) {
			position[i] = words[i];
		}
		uint32_t *normal = p_data + uint64_t(p_layout.vertex_count) * p_layout.position_words + uint64_t(p_vertex) * p_layout.normal_words;
		for (uint32_t i = 0; i < p_layout.normal_words; i++) {
			normal[i] = words[p_layout.position_words + i];
		}
	}

	bool is_same(const Record &p_other, uint32_t p_words) const {
		uint32_t difference = 0;
		for (uint32_t i = 0; i < p_words; i++) {
			difference |= words[i] ^ p_other.words[i];
		}
		return difference == 0;
	}
};

struct Entry {
	uint32_t shape;
	uint32_t vertex;
};

bool is_layout_valid(const BlendShapePacker::Layout &p_layout) {
	return p_layout.vertex_count > 0 && p_layout.shape_count > 0 && p_layout.position_words > 0 && p_layout.record_words() <= MAX_RECORD_WORDS;
}

// Lists what can't be left out. Compares bits, so that unpacking gives back exactly what was packed. p_left_out has a
// record for every vertex, or a single one if the strides are 0. Returns false if there are more than p_max_entries.
bool find_entries(const BlendShapePacker::Layout &p_layout, const uint32_t *p_shapes, const uint32_t *p_left_out, uint32_t p_position_stride, uint32_t p_normal_stride, uint64_t p_max_entries, LocalVector<Entry> &r_entries) {
	r_entries.clear();
	const uint32_t *left_out_normals = p_left_out + (p_normal_stride > 0 ? uint64_t(p_layout.vertex_count) * p_position_stride : p_layout.position_words);
	for (uint32_t i = 0; i < p_layout.shape_count; i++) {
		const uint32_t *position = p_shapes + p_layout.shape_words() * i;
		const uint32_t *normal = position + uint64_t(p_layout.vertex_count) * p_layout.position_words;
		const uint32_t *left_out_position = p_left_out;
		const uint32_t *left_out_normal = left_out_normals;
		for (uint32_t j = 0; j < p_layout.vertex_count; j++) {
			uint32_t difference = 0;
			for (uint32_t k = 0; k < p_layout.position_words; k++) {
				difference |= position[k] ^ left_out_position[k];
			}
			for (uint32_t k = 0; k < p_layout.normal_words; k++) {
				difference |= normal[k] ^ left_out_normal[k];
			}
			if (difference != 0) {
				if (r_entries.size() >= p_max_entries) {
					return false;
				}
				r_entries.push_back({ i, j });
			}
			position += p_layout.position_words;
			normal += p_layout.normal_words;
			left_out_position += p_position_stride;
			left_out_normal += p_normal_stride;
		}
	}
	return true;
}

// The record that the data holds most often, if one makes up more than half of it (Boyer-Moore majority vote).
Record find_common_record(const BlendShapePacker::Layout &p_layout, const uint32_t *p_shapes) {
	Record common;
	Record record;
	uint64_t votes = 0;
	for (uint32_t i = 0; i < p_layout.shape_count; i++) {
		for (uint32_t j = 0; j < p_layout.vertex_count; j++) {
			record.read(p_layout, p_shapes + p_layout.shape_words() * i, j);
			if (votes == 0) {
				common = record;
				votes = 1;
			} else if (record.is_same(common, p_layout.record_words())) {
				votes++;
			} else {
				votes--;
			}
		}
	}
	return common;
}

} // namespace

BlendShapePacker::Storage BlendShapePacker::pack(const Layout &p_layout, Span<uint8_t> p_vertices, Span<uint8_t> p_shapes, Vector<uint8_t> &r_packed) {
	if (!is_layout_valid(p_layout)) {
		return STORAGE_FULL;
	}
	const uint64_t shape_words = p_layout.shape_words();
	const uint64_t full_words = shape_words * p_layout.shape_count;
	if (p_vertices.size() < shape_words * sizeof(uint32_t) || p_shapes.size() != full_words * sizeof(uint32_t)) {
		return STORAGE_FULL;
	}

	const uint32_t *shapes = reinterpret_cast<const uint32_t *>(p_shapes.ptr());
	const uint32_t record_words = p_layout.record_words();
	const uint64_t head_words = record_words + uint64_t(p_layout.vertex_count) + 1;
	// Reading a packed shape takes an extra step, so it has to save at least a quarter.
	const uint64_t max_words = MIN(full_words / 4 * 3, uint64_t(UINT32_MAX));
	if (head_words > max_words) {
		return STORAGE_FULL;
	}
	const uint64_t max_entries = (max_words - head_words) / (1 + record_words);

	Storage storage = STORAGE_REST_LEFT_OUT;
	Record common;
	LocalVector<Entry> entries;
	if (!find_entries(p_layout, shapes, reinterpret_cast<const uint32_t *>(p_vertices.ptr()), p_layout.position_words, p_layout.normal_words, max_entries, entries)) {
		storage = STORAGE_RECORD_LEFT_OUT;
		common = find_common_record(p_layout, shapes);
		if (!find_entries(p_layout, shapes, common.words, 0, 0, max_entries, entries)) {
			return STORAGE_FULL;
		}
	}

	Vector<uint8_t> packed;
	packed.resize((head_words + uint64_t(entries.size()) * (1 + record_words)) * sizeof(uint32_t));
	uint32_t *out = reinterpret_cast<uint32_t *>(packed.ptrw());
	for (uint32_t i = 0; i < record_words; i++) {
		out[i] = common.words[i];
	}
	uint32_t *starts = out + record_words;
	uint32_t *entry_shapes = starts + p_layout.vertex_count + 1;
	uint32_t *entry_records = entry_shapes + entries.size();

	// The entries are listed by shape. Counting those of each vertex tells where each goes.
	LocalVector<uint32_t> next;
	next.resize_initialized(p_layout.vertex_count);
	for (const Entry &entry : entries) {
		next[entry.vertex]++;
	}
	uint32_t start = 0;
	for (uint32_t i = 0; i < p_layout.vertex_count; i++) {
		const uint32_t count = next[i];
		starts[i] = start;
		next[i] = start;
		start += count;
	}
	starts[p_layout.vertex_count] = start;

	Record record;
	for (const Entry &entry : entries) {
		const uint32_t at = next[entry.vertex]++;
		entry_shapes[at] = entry.shape;
		record.read(p_layout, shapes + shape_words * entry.shape, entry.vertex);
		for (uint32_t i = 0; i < record_words; i++) {
			entry_records[uint64_t(at) * record_words + i] = record.words[i];
		}
	}

	r_packed = packed;
	return storage;
}

Vector<uint8_t> BlendShapePacker::unpack(const Layout &p_layout, Storage p_storage, Span<uint8_t> p_vertices, Span<uint8_t> p_packed) {
	ERR_FAIL_COND_V(p_storage == STORAGE_FULL || !is_layout_valid(p_layout), Vector<uint8_t>());
	const uint64_t shape_words = p_layout.shape_words();
	const uint32_t record_words = p_layout.record_words();
	const uint64_t head_words = record_words + uint64_t(p_layout.vertex_count) + 1;
	ERR_FAIL_COND_V(p_vertices.size() < shape_words * sizeof(uint32_t) || p_packed.size() < head_words * sizeof(uint32_t), Vector<uint8_t>());

	const uint32_t *vertices = reinterpret_cast<const uint32_t *>(p_vertices.ptr());
	const uint32_t *in = reinterpret_cast<const uint32_t *>(p_packed.ptr());
	const uint32_t *starts = in + record_words;
	const uint32_t entry_count = starts[p_layout.vertex_count];
	const uint32_t *entry_shapes = starts + p_layout.vertex_count + 1;
	const uint32_t *entry_records = entry_shapes + entry_count;
	ERR_FAIL_COND_V(p_packed.size() != (head_words + uint64_t(entry_count) * (1 + record_words)) * sizeof(uint32_t), Vector<uint8_t>());

	Vector<uint8_t> full;
	full.resize(shape_words * p_layout.shape_count * sizeof(uint32_t));
	uint32_t *out = reinterpret_cast<uint32_t *>(full.ptrw());

	Record left_out;
	for (uint32_t i = 0; i < record_words; i++) {
		left_out.words[i] = in[i];
	}
	for (uint32_t i = 0; i < p_layout.shape_count; i++) {
		for (uint32_t j = 0; j < p_layout.vertex_count; j++) {
			if (p_storage == STORAGE_REST_LEFT_OUT) {
				left_out.read(p_layout, vertices, j);
			}
			left_out.write(p_layout, out + shape_words * i, j);
		}
	}
	for (uint32_t j = 0; j < p_layout.vertex_count; j++) {
		ERR_FAIL_COND_V(starts[j] > starts[j + 1] || starts[j + 1] > entry_count, Vector<uint8_t>());
		for (uint32_t entry = starts[j]; entry < starts[j + 1]; entry++) {
			ERR_FAIL_UNSIGNED_INDEX_V(entry_shapes[entry], p_layout.shape_count, Vector<uint8_t>());
			Record record;
			for (uint32_t k = 0; k < record_words; k++) {
				record.words[k] = entry_records[uint64_t(entry) * record_words + k];
			}
			record.write(p_layout, out + shape_words * entry_shapes[entry], j);
		}
	}
	return full;
}
