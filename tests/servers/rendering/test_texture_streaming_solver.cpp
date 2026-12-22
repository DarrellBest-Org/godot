/**************************************************************************/
/*  test_texture_streaming_solver.cpp                                       */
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

TEST_FORCE_LINK(test_texture_streaming_solver)

#include "servers/rendering/storage/texture_streaming_solver.h"

namespace TestTextureStreamingSolver {

using Item = TextureStreamingSolver::Item;

// Mips of 1024, 256, 64, 16 and 4 bytes. The last one is the tail.
static constexpr uint8_t TAIL = 4;
static constexpr uint64_t CHAIN[TAIL + 1] = { 1364, 340, 84, 20, 4 };

static Item _visible(uint8_t p_wanted, float p_importance = 1.0f) {
	Item item;
	for (uint32_t i = 0; i <= TAIL; i++) {
		item.chain_bytes[i] = CHAIN[i];
	}
	item.tail_mip = TAIL;
	item.resident_mip = TAIL;
	item.wanted_mip = p_wanted;
	item.visible = true;
	item.importance = p_importance;
	return item;
}

static Item _cached(uint8_t p_resident, uint64_t p_last_used_frame) {
	Item item = _visible(0);
	item.visible = false;
	item.resident_mip = p_resident;
	item.last_used_frame = p_last_used_frame;
	return item;
}

TEST_CASE("[TextureStreamingSolver] Everything fits") {
	LocalVector<Item> items = { _visible(0), _visible(2), _cached(TAIL, 0) };
	const TextureStreamingSolver::Result result = TextureStreamingSolver::solve(items, 10000);
	CHECK(items[0].target_mip == 0);
	CHECK(items[1].target_mip == 2);
	CHECK(items[2].target_mip == TAIL);
	CHECK(result.target_bytes == CHAIN[0] + CHAIN[2] + CHAIN[TAIL]);
	CHECK(result.wanted_bytes == result.target_bytes);
}

TEST_CASE("[TextureStreamingSolver] The budget holds, whatever is asked for") {
	for (uint64_t budget = 40; budget < 14000; budget += 97) {
		LocalVector<Item> items;
		for (int i = 0; i < 10; i++) {
			items.push_back(i % 3 == 2 ? _cached(i % 5, i) : _visible(i % 4, i));
		}
		const TextureStreamingSolver::Result result = TextureStreamingSolver::solve(items, budget);
		uint64_t total = 0;
		for (const Item &item : items) {
			CHECK(item.target_mip <= TAIL);
			total += item.chain_bytes[item.target_mip];
		}
		CAPTURE(budget);
		CHECK(total == result.target_bytes);
		CHECK(total <= budget);
	}
}

TEST_CASE("[TextureStreamingSolver] Every texture loses one mip before any loses two") {
	LocalVector<Item> items = { _visible(0, 1), _visible(0, 2), _visible(0, 3) };

	TextureStreamingSolver::solve(items, CHAIN[1] * 3);
	CHECK(items[0].target_mip == 1);
	CHECK(items[1].target_mip == 1);
	CHECK(items[2].target_mip == 1);

	TextureStreamingSolver::solve(items, CHAIN[1] * 3 - 1);
	CHECK(items[0].target_mip == 2);
	CHECK(items[1].target_mip == 1);
	CHECK(items[2].target_mip == 1);
}

TEST_CASE("[TextureStreamingSolver] The least important texture loses detail first") {
	LocalVector<Item> items = { _visible(0, 30), _visible(0, 10), _visible(0, 20) };
	const TextureStreamingSolver::Result result = TextureStreamingSolver::solve(items, CHAIN[0] * 2 + CHAIN[1]);
	CHECK(items[0].target_mip == 0);
	CHECK(items[1].target_mip == 1);
	CHECK(items[2].target_mip == 0);
	CHECK(result.wanted_bytes == CHAIN[0] * 3);
}

TEST_CASE("[TextureStreamingSolver] Spare room keeps the most recently used textures loaded") {
	LocalVector<Item> items = { _visible(0), _cached(0, 5), _cached(0, 9) };

	TextureStreamingSolver::solve(items, CHAIN[0] * 3);
	CHECK(items[1].target_mip == 0);
	CHECK(items[2].target_mip == 0);

	TextureStreamingSolver::solve(items, CHAIN[0] * 2 + CHAIN[TAIL]);
	CHECK(items[0].target_mip == 0);
	CHECK(items[1].target_mip == TAIL);
	CHECK(items[2].target_mip == 0);

	// What is visible always comes before what is only cached.
	TextureStreamingSolver::solve(items, CHAIN[0] + CHAIN[TAIL] * 2);
	CHECK(items[0].target_mip == 0);
	CHECK(items[1].target_mip == TAIL);
	CHECK(items[2].target_mip == TAIL);
}

TEST_CASE("[TextureStreamingSolver] A visible texture keeps finer mips it already has when there is room") {
	LocalVector<Item> items = { _visible(2) };
	items[0].resident_mip = 1;
	TextureStreamingSolver::solve(items, CHAIN[1]);
	CHECK(items[0].target_mip == 1);
	TextureStreamingSolver::solve(items, CHAIN[1] - 1);
	CHECK(items[0].target_mip == 2);
}

TEST_CASE("[TextureStreamingSolver] Pinned textures and tails stay, even over budget") {
	LocalVector<Item> items = { _visible(3), _visible(0), _cached(0, 1) };
	items[0].pinned = true;
	const TextureStreamingSolver::Result result = TextureStreamingSolver::solve(items, 100);
	CHECK(items[0].target_mip == 0);
	CHECK(items[1].target_mip == TAIL);
	CHECK(items[2].target_mip == TAIL);
	CHECK(result.target_bytes == CHAIN[0] + CHAIN[TAIL] * 2);
}

TEST_CASE("[TextureStreamingSolver] No textures") {
	LocalVector<Item> items;
	CHECK(TextureStreamingSolver::solve(items, 0).target_bytes == 0);
}

TEST_CASE("[TextureStreamingSolver] Level of detail") {
	CHECK(TextureStreamingSolver::compute_lod(1024, 1024) == doctest::Approx(0));
	CHECK(TextureStreamingSolver::compute_lod(1024, 256) == doctest::Approx(2));
	CHECK(TextureStreamingSolver::compute_lod(1024, 4096) == doctest::Approx(-2));
	CHECK(Math::is_finite(TextureStreamingSolver::compute_lod(1024, 0)));
}

TEST_CASE("[TextureStreamingSolver] First resident mip for a level of detail") {
	CHECK(TextureStreamingSolver::lod_to_mip(-3.0f, 0, TAIL) == 0);
	CHECK(TextureStreamingSolver::lod_to_mip(100.0f, 0, TAIL) == TAIL);

	// Trilinear filtering at level 1.9 reads mips 1 and 2.
	CHECK(TextureStreamingSolver::lod_to_mip(1.9f, TAIL, TAIL) == 1);

	// Finer right away, coarser only past the boundary.
	CHECK(TextureStreamingSolver::lod_to_mip(1.99f, 2, TAIL) == 1);
	CHECK(TextureStreamingSolver::lod_to_mip(2.1f, 1, TAIL) == 1);
	CHECK(TextureStreamingSolver::lod_to_mip(2.3f, 1, TAIL) == 2);
}

TEST_CASE("[TextureStreamingSolver] Unconfirmed textures give up their detail first") {
	LocalVector<Item> items = { _visible(0, 1.0f), _visible(0, 100.0f) };
	items[1].confirmed = false;

	TextureStreamingSolver::solve(items, CHAIN[0] + CHAIN[2]);
	CHECK(items[0].target_mip == 0);
	CHECK(items[1].target_mip == 2);

	TextureStreamingSolver::solve(items, CHAIN[1] + CHAIN[TAIL]);
	CHECK(items[0].target_mip == 1);
	CHECK(items[1].target_mip == TAIL);

	TextureStreamingSolver::solve(items, 2 * CHAIN[0]);
	CHECK_MESSAGE(items[1].target_mip == 0, "They are loaded when there is room.");
}

TEST_CASE("[TextureStreamingSolver] Required memory is the pinned textures and the tails") {
	LocalVector<Item> items = { _visible(0), _visible(2), _cached(1, 0) };
	items[1].pinned = true;
	CHECK(TextureStreamingSolver::solve(items, 1).required_bytes == CHAIN[TAIL] + CHAIN[0] + CHAIN[TAIL]);
}

} // namespace TestTextureStreamingSolver
