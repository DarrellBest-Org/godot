/**************************************************************************/
/*  virtual_geometry_budget.h                                               */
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

// Shares the video memory for pages between the meshes that are drawn: the pages
// that matter most get it, whichever mesh they belong to.
class VirtualGeometryBudget {
public:
	// Steps of page priorities that are told apart: an eighth of an octave of error each.
	static constexpr uint32_t LEVEL_SIZE = 8;
	static constexpr uint32_t LEVEL_COUNT = 192;

	struct Consumer {
		uint32_t page_size = 0; // Bytes.
		uint32_t min_slots = 0; // Always granted.
		uint32_t max_slots = 0;
		// Pages wanted in each level, besides those of min_slots that are always loaded.
		// Null for none.
		const LocalVector<uint32_t> *wanted = nullptr;
		uint32_t wanted_count = 0; // Of all levels.
		uint32_t always_loaded = 0;

		uint32_t slots = 0; // The result.
	};

	static uint32_t get_level(uint32_t p_priority) { return MIN(p_priority / LEVEL_SIZE, LEVEL_COUNT - 1); }

	// Sets the slots of each consumer. Returns true if all get what they want.
	static bool share(LocalVector<Consumer> &r_consumers, uint64_t p_bytes);
};
