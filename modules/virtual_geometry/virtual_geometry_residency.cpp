/**************************************************************************/
/*  virtual_geometry_residency.cpp                                        */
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

#include "virtual_geometry_residency.h"

#include "core/error/error_macros.h"

void VirtualGeometryResidency::setup(uint32_t p_page_count, uint32_t p_root_page_count, uint32_t p_slot_count, const LocalVector<uint32_t> &p_needs, const LocalVector<uint32_t> &p_needs_offset) {
	ERR_FAIL_COND(p_slot_count < p_root_page_count || p_root_page_count > p_page_count || p_needs_offset.size() != p_page_count + 1);
	needs = p_needs;
	needs_offset = p_needs_offset;
	root_page_count = p_root_page_count;
	loaded_count = p_root_page_count;
	slot_count = p_slot_count;
	updates = 0;
	pages.clear();
	pages.resize(p_page_count);
	for (uint32_t i = 0; i < p_root_page_count; i++) {
		pages[i].slot = i;
	}
	free_slots.clear();
	for (uint32_t slot = p_slot_count; slot > p_root_page_count; slot--) {
		free_slots.push_back(slot - 1);
	}
}

void VirtualGeometryResidency::add_slots(uint32_t p_count) {
	slot_count += p_count;
	for (uint32_t i = 1; i <= p_count; i++) {
		free_slots.push_back(slot_count - i);
	}
}

void VirtualGeometryResidency::_set_priorities(const uint32_t *p_priorities) {
	// A page is wanted at least as much as those that need it. Pages only need
	// earlier ones, so going backwards settles each before it is passed on.
	for (uint32_t i = 0; i < pages.size(); i++) {
		pages[i].priority = p_priorities[i];
	}
	for (uint32_t i = pages.size(); i-- > root_page_count;) {
		Page &page = pages[i];
		if (page.priority == 0) {
			continue;
		}
		page.last_wanted = updates;
		for (uint32_t n = needs_offset[i]; n < needs_offset[i + 1]; n++) {
			pages[needs[n]].priority = MAX(pages[needs[n]].priority, page.priority);
		}
	}
}

uint32_t VirtualGeometryResidency::count_wanted(const uint32_t *p_priorities) {
	_set_priorities(p_priorities);
	uint32_t wanted = root_page_count;
	for (uint32_t i = root_page_count; i < pages.size(); i++) {
		wanted += pages[i].priority > 0 ? 1 : 0;
	}
	return wanted;
}

void VirtualGeometryResidency::update(const uint32_t *p_priorities, uint32_t p_max_loads, LocalVector<uint32_t> &r_dropped, LocalVector<Load> &r_loaded) {
	r_dropped.clear();
	r_loaded.clear();
	updates++;
	_set_priorities(p_priorities);

	struct Entry {
		uint32_t page = 0;
		uint32_t priority = 0;
		uint64_t last_wanted = 0;
	};
	struct MostWanted {
		bool operator()(const Entry &p_a, const Entry &p_b) const {
			return p_a.priority != p_b.priority ? p_a.priority > p_b.priority : p_a.page < p_b.page;
		}
	};
	struct LeastWanted {
		bool operator()(const Entry &p_a, const Entry &p_b) const {
			if (p_a.priority != p_b.priority) {
				return p_a.priority < p_b.priority;
			}
			return p_a.last_wanted != p_b.last_wanted ? p_a.last_wanted < p_b.last_wanted : p_a.page > p_b.page;
		}
	};
	// Both orders put a page and those it needs the right way around.
	LocalVector<Entry> missing;
	LocalVector<Entry> loaded;
	for (uint32_t i = root_page_count; i < pages.size(); i++) {
		const Page &page = pages[i];
		if (page.slot != NO_SLOT) {
			loaded.push_back({ i, page.priority, page.last_wanted });
		} else if (page.priority > 0) {
			missing.push_back({ i, page.priority, page.last_wanted });
		}
	}
	missing.sort_custom<MostWanted>();
	loaded.sort_custom<LeastWanted>();

	uint32_t next_victim = 0;
	for (const Entry &entry : missing) {
		if (r_loaded.size() >= p_max_loads) {
			break;
		}
		if (free_slots.is_empty()) {
			if (next_victim >= loaded.size()) {
				break;
			}
			const Entry &victim = loaded[next_victim];
			if (victim.priority > 0 && victim.priority + REPLACE_MARGIN >= entry.priority) {
				break; // The others are wanted less than this one.
			}
			next_victim++;
			free_slots.push_back(pages[victim.page].slot);
			pages[victim.page].slot = NO_SLOT;
			loaded_count--;
			r_dropped.push_back(victim.page);
		}
		const uint32_t slot = free_slots[free_slots.size() - 1];
		free_slots.resize(free_slots.size() - 1);
		pages[entry.page].slot = slot;
		loaded_count++;
		r_loaded.push_back({ entry.page, slot });
	}
}
