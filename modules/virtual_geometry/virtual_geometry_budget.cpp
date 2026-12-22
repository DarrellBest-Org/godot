/**************************************************************************/
/*  virtual_geometry_budget.cpp                                             */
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
#include "virtual_geometry_budget.h"

bool VirtualGeometryBudget::share(LocalVector<Consumer> &r_consumers, uint64_t p_bytes) {
	// Mostly there is enough.
	uint64_t all = 0;
	for (Consumer &consumer : r_consumers) {
		consumer.slots = CLAMP(consumer.always_loaded + consumer.wanted_count, consumer.min_slots, consumer.max_slots);
		all += uint64_t(consumer.slots) * consumer.page_size;
	}
	if (all <= p_bytes) {
		return true;
	}

	uint64_t used = 0;
	LocalVector<uint32_t> asked; // Pages of each consumer down to the current level.
	for (Consumer &consumer : r_consumers) {
		consumer.slots = consumer.min_slots;
		used += uint64_t(consumer.min_slots) * consumer.page_size;
		asked.push_back(consumer.always_loaded);
	}
	for (uint32_t level = LEVEL_COUNT; level-- > 0;) {
		uint64_t more = 0;
		for (uint32_t i = 0; i < r_consumers.size(); i++) {
			const Consumer &consumer = r_consumers[i];
			if (consumer.wanted != nullptr) {
				asked[i] += (*consumer.wanted)[level];
			}
			const uint32_t slots = CLAMP(asked[i], consumer.slots, consumer.max_slots);
			more += uint64_t(slots - consumer.slots) * consumer.page_size;
		}
		if (more == 0) {
			continue;
		}
		const uint64_t left = p_bytes - MIN(used, p_bytes);
		const bool fits = more <= left;
		for (uint32_t i = 0; i < r_consumers.size(); i++) {
			Consumer &consumer = r_consumers[i];
			const uint32_t slots = CLAMP(asked[i], consumer.slots, consumer.max_slots);
			// The level that doesn't fit is wanted equally by all: each gets the same part of it.
			consumer.slots += fits ? slots - consumer.slots : uint32_t(double(slots - consumer.slots) * (double(left) / double(more)));
		}
		if (!fits) {
			return false;
		}
		used += more;
	}
	return true;
}
