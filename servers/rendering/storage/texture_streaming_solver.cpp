/**************************************************************************/
/*  texture_streaming_solver.cpp                                            */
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

#include "texture_streaming_solver.h"

#include "core/math/math_funcs.h"
#include "core/templates/sort_array.h"

static constexpr float COARSER_MIP_HYSTERESIS = 0.25f;

TextureStreamingSolver::Result TextureStreamingSolver::solve(LocalVector<Item> &r_items, uint64_t p_budget_bytes) {
	Result result;

	LocalVector<uint32_t> visible;
	LocalVector<uint32_t> cached; // Textures that hold finer mips than they need right now.
	uint64_t total = 0;

	for (uint32_t i = 0; i < r_items.size(); i++) {
		Item &item = r_items[i];
		if (item.pinned) {
			item.target_mip = 0;
		} else if (item.visible) {
			item.target_mip = MIN(item.wanted_mip, item.tail_mip);
			if (item.target_mip < item.tail_mip) {
				visible.push_back(i);
			}
		} else {
			item.target_mip = item.tail_mip;
		}
		if (item.resident_mip < item.target_mip) {
			cached.push_back(i);
		}
		total += item.chain_bytes[item.target_mip];
		result.required_bytes += item.chain_bytes[item.pinned ? 0 : item.tail_mip];
	}
	result.wanted_bytes = total;

	if (total > p_budget_bytes) {
		// Take one mip from every visible texture before taking a second one from any, least important first.
		struct ImportanceSort {
			const Item *items = nullptr;
			bool operator()(uint32_t p_a, uint32_t p_b) const {
				if (items[p_a].importance != items[p_b].importance) {
					return items[p_a].importance < items[p_b].importance;
				}
				return p_a < p_b;
			}
		};
		SortArray<uint32_t, ImportanceSort> sorter;
		sorter.compare.items = r_items.ptr();
		sorter.sort(visible.ptr(), visible.size());

		bool only_unconfirmed = true; // These give up everything before the others lose anything.
		bool dropped = true;
		while (total > p_budget_bytes && (dropped || only_unconfirmed)) {
			only_unconfirmed = only_unconfirmed && dropped;
			dropped = false;
			for (uint32_t index : visible) {
				Item &item = r_items[index];
				if (item.target_mip >= item.tail_mip || (only_unconfirmed && item.confirmed)) {
					continue;
				}
				total -= item.chain_bytes[item.target_mip] - item.chain_bytes[item.target_mip + 1];
				item.target_mip++;
				dropped = true;
				if (total <= p_budget_bytes) {
					break;
				}
			}
		}
	} else if (!cached.is_empty()) {
		// Room to spare: keep what is already loaded, most recently used first, so that turning the camera
		// back doesn't read it from disk again.
		struct RecentSort {
			const Item *items = nullptr;
			bool operator()(uint32_t p_a, uint32_t p_b) const {
				if (items[p_a].last_used_frame != items[p_b].last_used_frame) {
					return items[p_a].last_used_frame > items[p_b].last_used_frame;
				}
				return p_a < p_b;
			}
		};
		SortArray<uint32_t, RecentSort> sorter;
		sorter.compare.items = r_items.ptr();
		sorter.sort(cached.ptr(), cached.size());

		for (uint32_t index : cached) {
			Item &item = r_items[index];
			const uint64_t extra = item.chain_bytes[item.resident_mip] - item.chain_bytes[item.target_mip];
			// Whole chains only: trimming a cached texture would cost a reload for a guess about the future.
			if (total + extra <= p_budget_bytes) {
				total += extra;
				item.target_mip = item.resident_mip;
			}
		}
	}

	result.target_bytes = total;
	return result;
}

float TextureStreamingSolver::compute_lod(float p_texels_per_uv, float p_pixels_per_uv) {
	return Math::log2(p_texels_per_uv / MAX(p_pixels_per_uv, 1e-6f));
}

uint8_t TextureStreamingSolver::lod_to_mip(float p_lod, uint8_t p_previous_mip, uint8_t p_tail_mip) {
	const int mip = CLAMP((int)Math::floor(p_lod), 0, (int)p_tail_mip);
	if (mip > p_previous_mip && p_lod < p_previous_mip + 1.0f + COARSER_MIP_HYSTERESIS) {
		return p_previous_mip;
	}
	return mip;
}
