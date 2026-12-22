/**************************************************************************/
/*  ray_tracing_range_allocator.h                                         */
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

#include "core/templates/local_vector.h"

#include <cstdint>

namespace RendererRD {

// First-fit range allocator over a linear heap of elements (vertices or indices), with coalescing frees.
// The ray tracing scene keeps all its geometry in a few large GPU buffers; this tracks which ranges are taken.
// Pure bookkeeping: no GPU calls, so it is unit tested on its own.
class RayTracingRangeAllocator {
public:
	static constexpr uint32_t INVALID = UINT32_MAX;

	// A run of elements that compact() moved.
	struct Move {
		uint32_t from = 0;
		uint32_t to = 0;
		uint32_t size = 0;
	};

private:
	struct Range {
		uint32_t offset = 0;
		uint32_t size = 0;
	};

	// Free ranges, sorted by offset, never adjacent (adjacent ones are merged).
	LocalVector<Range> free_ranges;
	uint32_t capacity = 0;
	uint32_t used = 0;

public:
	void reset(uint32_t p_capacity) {
		free_ranges.clear();
		capacity = p_capacity;
		used = 0;
		if (p_capacity > 0) {
			free_ranges.push_back({ 0, p_capacity });
		}
	}

	uint32_t get_capacity() const { return capacity; }
	uint32_t get_used() const { return used; }
	uint32_t get_free_range_count() const { return free_ranges.size(); }

	uint32_t get_largest_free() const {
		uint32_t largest = 0;
		for (const Range &r : free_ranges) {
			largest = r.size > largest ? r.size : largest;
		}
		return largest;
	}

	// Returns the offset of a range of p_size elements, or INVALID when nothing fits (grow, then retry).
	uint32_t allocate(uint32_t p_size) {
		if (p_size == 0) {
			return INVALID;
		}
		for (uint32_t i = 0; i < free_ranges.size(); i++) {
			Range &r = free_ranges[i];
			if (r.size < p_size) {
				continue;
			}
			const uint32_t offset = r.offset;
			if (r.size == p_size) {
				free_ranges.remove_at(i);
			} else {
				r.offset += p_size;
				r.size -= p_size;
			}
			used += p_size;
			return offset;
		}
		return INVALID;
	}

	// Gives a range back. Ranges must come from allocate() with the same size.
	void free(uint32_t p_offset, uint32_t p_size) {
		if (p_size == 0 || p_offset == INVALID) {
			return;
		}
		uint32_t insert_at = 0;
		while (insert_at < free_ranges.size() && free_ranges[insert_at].offset < p_offset) {
			insert_at++;
		}
		free_ranges.insert(insert_at, { p_offset, p_size });
		used -= p_size;

		// Merge with the next range, then with the previous one.
		if (insert_at + 1 < free_ranges.size() && free_ranges[insert_at].offset + free_ranges[insert_at].size == free_ranges[insert_at + 1].offset) {
			free_ranges[insert_at].size += free_ranges[insert_at + 1].size;
			free_ranges.remove_at(insert_at + 1);
		}
		if (insert_at > 0 && free_ranges[insert_at - 1].offset + free_ranges[insert_at - 1].size == free_ranges[insert_at].offset) {
			free_ranges[insert_at - 1].size += free_ranges[insert_at].size;
			free_ranges.remove_at(insert_at);
		}
	}

	// Extends the heap; taken ranges keep their offsets (the caller copies the old buffer into the new one).
	void grow(uint32_t p_new_capacity) {
		if (p_new_capacity <= capacity) {
			return;
		}
		const uint32_t added = p_new_capacity - capacity;
		const uint32_t old_capacity = capacity;
		capacity = p_new_capacity;
		used += added; // free() below subtracts it again.
		free(old_capacity, added);
	}

	// Packs the taken ranges at the start of a heap of p_new_capacity (at least get_used()), in the order they had.
	// r_moves gets them with neighbours merged, sorted, including those that stay where they are.
	void compact(uint32_t p_new_capacity, LocalVector<Move> &r_moves) {
		r_moves.clear();
		uint32_t from = 0;
		uint32_t to = 0;
		const auto move_until = [&](uint32_t p_end) {
			if (p_end > from) {
				r_moves.push_back({ from, to, p_end - from });
				to += p_end - from;
			}
		};
		for (const Range &r : free_ranges) {
			move_until(r.offset);
			from = r.offset + r.size;
		}
		move_until(capacity);
		reset(p_new_capacity > to ? p_new_capacity : to);
		allocate(to);
	}

	// Where compact() put a range that started at p_offset.
	static uint32_t moved_offset(const LocalVector<Move> &p_moves, uint32_t p_offset) {
		uint32_t first = 0;
		uint32_t last = p_moves.size();
		while (last - first > 1) {
			const uint32_t middle = (first + last) / 2;
			if (p_moves[middle].from <= p_offset) {
				first = middle;
			} else {
				last = middle;
			}
		}
		return p_moves[first].to + (p_offset - p_moves[first].from);
	}

	// Capacity to grow to so that a range of p_size fits in the added tail alone: doubles, at least p_minimum.
	static uint32_t grown_capacity(uint32_t p_capacity, uint32_t p_size, uint32_t p_minimum) {
		uint64_t target = p_capacity > 0 ? uint64_t(p_capacity) : uint64_t(p_minimum);
		while (target - p_capacity < p_size || target < p_minimum) {
			target *= 2;
		}
		return target > UINT32_MAX ? UINT32_MAX : uint32_t(target);
	}
};

// Decides when a heap gives memory back: once no more than a quarter of it has been in use for DELAY_FRAMES. It keeps
// at least twice the most that was in use meanwhile, so what is in use has to double before the heap grows again, and
// a level that frees its geometry and loads the next one soon after keeps its heap.
class RayTracingHeapShrinker {
	uint32_t frames = 0;
	uint32_t peak = 0;

public:
	static constexpr uint32_t DELAY_FRAMES = 240;

	// Call once per frame. Returns the capacity the heap should have.
	uint32_t update(uint32_t p_used, uint32_t p_capacity, uint32_t p_minimum) {
		if (p_capacity <= p_minimum || p_used > p_capacity / 4) {
			frames = 0;
			peak = 0;
			return p_capacity;
		}
		peak = p_used > peak ? p_used : peak;
		frames++;
		if (frames < DELAY_FRAMES) {
			return p_capacity;
		}
		uint32_t target = p_minimum;
		while (target / 2 < peak) {
			target *= 2;
		}
		frames = 0;
		peak = 0;
		return target < p_capacity ? target : p_capacity;
	}
};

} // namespace RendererRD
