/**************************************************************************/
/*  virtual_geometry_residency.h                                          */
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

// Decides which pages of a VirtualGeometryPages are loaded into a fixed number
// of slots. Knows nothing of the GPU or of what a page holds.
//
// A page is loaded only after all pages it needs, and dropped only after all
// pages that need it.
class VirtualGeometryResidency {
public:
	struct Load {
		uint32_t page = 0;
		uint32_t slot = 0;
	};

private:
	struct Entry {
		uint32_t page = 0;
		uint32_t priority = 0;
		uint64_t last_wanted = 0;
	};
	struct LeastWanted {
		bool operator()(const Entry &p_a, const Entry &p_b) const;
	};

	void _set_priorities(const uint32_t *p_priorities);

	static constexpr uint32_t NO_SLOT = 0xFFFFFFFF;

	struct Page {
		uint32_t slot = NO_SLOT;
		uint32_t priority = 0;
		uint64_t last_wanted = 0;
	};

	LocalVector<Page> pages;
	LocalVector<uint32_t> needs;
	LocalVector<uint32_t> needs_offset;
	LocalVector<uint32_t> free_slots;
	uint32_t root_page_count = 0;
	uint32_t loaded_count = 0;
	uint32_t slot_count = 0;
	uint64_t updates = 0;

public:
	// A page takes the place of a loaded one only if it is wanted this much more,
	// so two pages that are wanted about as much don't take turns.
	static constexpr uint32_t REPLACE_MARGIN = 16;

	// The root pages start out loaded in the slots with their own numbers.
	void setup(uint32_t p_page_count, uint32_t p_root_page_count, uint32_t p_slot_count, const LocalVector<uint32_t> &p_needs, const LocalVector<uint32_t> &p_needs_offset);

	void add_slots(uint32_t p_count);
	struct Move {
		uint32_t page = 0;
		uint32_t from = 0;
		uint32_t to = 0;
	};
	// Gives up the last slots. The least wanted pages are dropped to fit, and those
	// left in the slots that go are moved to free ones. The roots have to fit.
	void remove_slots(uint32_t p_count, LocalVector<uint32_t> &r_dropped, LocalVector<Move> &r_moved);
	// Takes back loads that failed: the last ones update() returned.
	void cancel(const LocalVector<Load> &p_loads);
	// Counts the pages that are wanted, besides the roots, in each level of VirtualGeometryBudget.
	// Returns their number.
	uint32_t count_wanted(const uint32_t *p_priorities, LocalVector<uint32_t> &r_levels);

	// p_priorities says how much each page is wanted, 0 for not at all. Fills
	// r_dropped before r_loaded: a slot can go from one to the other.
	void update(const uint32_t *p_priorities, uint32_t p_max_loads, LocalVector<uint32_t> &r_dropped, LocalVector<Load> &r_loaded);

	bool is_loaded(uint32_t p_page) const { return pages[p_page].slot != NO_SLOT; }
	uint32_t get_slot(uint32_t p_page) const { return pages[p_page].slot; }
	uint32_t get_slot_count() const { return slot_count; }
	uint32_t get_loaded_count() const { return loaded_count; }
};
