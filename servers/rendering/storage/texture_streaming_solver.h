/**************************************************************************/
/*  texture_streaming_solver.h                                              */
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
#include "core/typedefs.h"

// Decides which mip level each streamed texture should keep in video memory so that the total fits a budget.
// Has no dependency on a rendering backend, so it can be unit tested on its own.
//
// Mip numbers are "first resident mip": 0 is the full resolution, higher is smaller.
class TextureStreamingSolver {
public:
	static constexpr uint32_t MAX_MIPS = 16;

	struct Item {
		// Size in bytes of the mip chain that starts at each mip. Decreasing.
		uint64_t chain_bytes[MAX_MIPS] = {};
		uint8_t tail_mip = 0; // Smallest chain that is ever kept. Always resident.
		uint8_t resident_mip = 0; // What is in video memory now.
		uint8_t wanted_mip = 0; // What the visible surfaces need. Ignored unless visible.
		bool visible = false;
		bool confirmed = true; // False if the texture is only assumed to be on screen, for example because it may be hidden behind something.
		bool pinned = false; // Always full resolution, whatever the budget is.
		float importance = 0.0f; // Under pressure, visible textures with a low importance lose detail first.
		uint64_t last_used_frame = 0; // Textures out of view are evicted least recently used first.

		uint8_t target_mip = 0; // Result.
	};

	struct Result {
		uint64_t target_bytes = 0; // With every texture at its target mip.
		uint64_t wanted_bytes = 0; // What the current view asks for, before the budget is applied.
		uint64_t required_bytes = 0; // What can't be given up: the pinned textures and the tails.
	};

	// Fills target_mip of every item. The total only exceeds the budget when the pinned textures and the
	// tails do not fit in it by themselves.
	static Result solve(LocalVector<Item> &r_items, uint64_t p_budget_bytes);

	// Continuous mip level at which one texel covers one pixel. Negative when the texture is magnified.
	static float compute_lod(float p_texels_per_uv, float p_pixels_per_uv);

	// Turns a continuous mip level into the first mip that must be resident. A finer mip is asked for right
	// away, a coarser one only once the level is well past the boundary, so that a camera that sways
	// around it doesn't reload the texture over and over.
	static uint8_t lod_to_mip(float p_lod, uint8_t p_previous_mip, uint8_t p_tail_mip);
};
