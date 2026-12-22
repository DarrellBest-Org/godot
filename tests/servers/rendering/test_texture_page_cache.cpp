/**************************************************************************/
/*  test_texture_page_cache.cpp                                             */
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

TEST_FORCE_LINK(test_texture_page_cache)

#include "servers/rendering/storage/texture_page_cache.h"

namespace TestTexturePageCache {

using Page = TexturePageCache::Page;
using Tile = TexturePageCache::Tile;

struct Found {
	Tile tile;
	uint32_t mip = 0;
	float fade = 0.0f;
	bool operator==(const Tile &p_tile) const { return tile.column == p_tile.column && tile.row == p_tile.row; }
};

// Looks up a page in the same way as streaming_feedback_inc.glsl.
static Found _find(const TexturePageCache &p_cache, uint32_t p_texture, uint32_t p_mip, uint32_t p_x, uint32_t p_y) {
	const uint32_t info = p_cache.get_shader_info(p_texture);
	const uint32_t side = MAX(info & 0xF, (info >> 4) & 0xF) - 7;
	const uint32_t square_mip = MIN(p_mip, side);
	const uint32_t start = ((4u << (2 * side)) - (4u << (2 * (side - square_mip)))) / 3 + (p_mip - square_mip);
	const uint32_t entry = p_cache.get_table()[(info >> 8) * 16 + start + (p_y << (side - square_mip)) + p_x];
	const uint32_t tile = p_cache.get_table()[entry & 0xFFFF];
	Found found;
	found.tile = { tile & 0xFF, (tile >> 8) & 0xFF };
	found.mip = entry >> 16;
	found.fade = (tile >> 16) / 65535.0f;
	return found;
}

// Loads everything that was asked for.
static uint32_t _load(TexturePageCache &r_cache, uint64_t p_frame) {
	uint32_t count = 0;
	LocalVector<Page> pages;
	do {
		r_cache.take_requests(p_frame, 16, pages);
		for (const Page &page : pages) {
			Tile tile;
			count += r_cache.commit(page, p_frame, tile);
		}
	} while (!pages.is_empty());
	return count;
}

TEST_CASE("[TexturePageCache] Supported sizes") {
	CHECK(TexturePageCache::is_size_supported(4096, 4096));
	CHECK(TexturePageCache::is_size_supported(16384, 1024));
	CHECK_FALSE(TexturePageCache::is_size_supported(16384, 512));
	CHECK_FALSE(TexturePageCache::is_size_supported(4096, 3000));
	CHECK_FALSE(TexturePageCache::is_size_supported(64, 64));
	CHECK_FALSE(TexturePageCache::is_size_supported(32768, 32768));
	CHECK(TexturePageCache::get_mip_count(1024, 1024) == 9); // Down to 4 texels.
	CHECK(TexturePageCache::get_first_single_page_mip(1024, 1024) == 3);
}

TEST_CASE("[TexturePageCache] The small mips are there from the start") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(8, 8);
	LocalVector<Tile> tiles;
	const uint32_t texture = cache.add_texture(pool, 1024, 1024, tiles);
	REQUIRE(texture != TexturePageCache::INVALID_TEXTURE);
	REQUIRE(tiles.size() == 6); // 128 to 4 texels.
	for (uint32_t mip = 0; mip < 9; mip++) {
		const uint32_t columns = MAX(8u >> mip, 1u);
		for (uint32_t i = 0; i < columns * columns; i++) {
			const Found found = _find(cache, texture, mip, i % columns, i / columns);
			CHECK(found.mip == MAX(mip, 3u));
			CHECK(found == tiles[MAX(mip, 3u) - 3]);
			CHECK(found.fade == 1.0f);
		}
	}
}

TEST_CASE("[TexturePageCache] Pages load from coarse to fine and replace what lies in them") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(8, 8);
	LocalVector<Tile> tiles;
	cache.add_texture(pool, 512, 512, tiles); // So that the numbers don't start at zero.
	const uint32_t texture = cache.add_texture(pool, 1024, 1024, tiles);

	cache.touch({ texture, 0, 5, 2 }, 1);
	LocalVector<Page> pages;
	cache.take_requests(1, 16, pages);
	REQUIRE(pages.size() == 3);
	CHECK(pages[0].mip == 2);
	CHECK(pages[1].mip == 1);
	CHECK(pages[2].mip == 0);
	CHECK(pages[0].x == 1);
	CHECK(pages[0].y == 0);

	Tile coarse;
	REQUIRE(cache.commit(pages[0], 1, coarse));
	CHECK(_find(cache, texture, 0, 5, 2) == coarse);
	CHECK(_find(cache, texture, 0, 4, 0) == coarse);
	CHECK(_find(cache, texture, 0, 7, 3) == coarse);
	CHECK(_find(cache, texture, 1, 2, 1) == coarse);
	CHECK(_find(cache, texture, 0, 3, 3).mip == 3);
	CHECK(_find(cache, texture, 0, 4, 4).mip == 3);

	// Out of order: a page that arrives late doesn't hide the finer one.
	Tile fine;
	REQUIRE(cache.commit(pages[2], 1, fine));
	Tile middle;
	REQUIRE(cache.commit(pages[1], 1, middle));
	CHECK(_find(cache, texture, 0, 5, 2) == fine);
	CHECK(_find(cache, texture, 0, 4, 2) == middle);
	CHECK(_find(cache, texture, 0, 4, 1) == coarse);

	// Loaded pages aren't asked for again.
	cache.touch({ texture, 0, 5, 2 }, 2);
	cache.take_requests(2, 16, pages);
	CHECK(pages.is_empty());
}

TEST_CASE("[TexturePageCache] Textures that aren't square") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(16, 16);
	LocalVector<Tile> tiles;
	const uint32_t texture = cache.add_texture(pool, 256, 2048, tiles);
	REQUIRE(texture != TexturePageCache::INVALID_TEXTURE);
	CHECK(tiles.size() == 3); // 16x128, 8x64, 4x32.
	cache.touch({ texture, 0, 1, 13 }, 1);
	cache.touch({ texture, 0, 2, 0 }, 1); // Doesn't exist.
	CHECK(_load(cache, 1) == 4);
	CHECK(_find(cache, texture, 0, 1, 13).mip == 0);
	CHECK(_find(cache, texture, 0, 0, 13).mip == 1);
	CHECK(_find(cache, texture, 0, 0, 14).mip == 2);
	CHECK(_find(cache, texture, 1, 0, 6).mip == 1);
	CHECK(_find(cache, texture, 2, 0, 3).mip == 2);
	CHECK(_find(cache, texture, 0, 1, 0).mip == 4);
	CHECK(_find(cache, texture, 6, 0, 0).mip == 6);
}

TEST_CASE("[TexturePageCache] Old pages make room, and what replaces them is coarser") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(4, 3); // 6 are always taken.
	LocalVector<Tile> tiles;
	const uint32_t texture = cache.add_texture(pool, 1024, 1024, tiles);
	cache.touch({ texture, 0, 0, 0 }, 1);
	cache.touch({ texture, 0, 7, 7 }, 1);
	CHECK(_load(cache, 1) == 6);

	// Everything is in use.
	cache.touch({ texture, 1, 0, 0 }, 9);
	cache.touch({ texture, 0, 7, 7 }, 9);
	cache.touch({ texture, 0, 0, 7 }, 9);
	cache.update(16, 1.0f);
	CHECK(_load(cache, 16) == 0);
	CHECK(_find(cache, texture, 0, 0, 0).mip == 0);

	// The page that nobody looked at goes first. The other new ones have to wait.
	const uint64_t later = TexturePageCache::KEEP_FRAMES + 8;
	cache.touch({ texture, 0, 0, 7 }, later);
	cache.update(later, 1.0f);
	CHECK(_load(cache, later) == 1);
	CHECK(_find(cache, texture, 0, 0, 0).mip == 1);
	CHECK(_find(cache, texture, 0, 7, 7).mip == 0);
	CHECK(_find(cache, texture, 0, 0, 7).mip == 2);
	CHECK(cache.get_loaded_count(texture) == 12);
}

TEST_CASE("[TexturePageCache] Requests of the past are dropped") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(8, 8);
	LocalVector<Tile> tiles;
	const uint32_t texture = cache.add_texture(pool, 1024, 1024, tiles);
	cache.touch({ texture, 0, 0, 0 }, 1);
	CHECK(cache.get_pending_count() == 3);
	LocalVector<Page> pages;
	cache.take_requests(2 + TexturePageCache::KEEP_FRAMES, 16, pages);
	CHECK(pages.is_empty());
	CHECK(cache.get_pending_count() == 0);

	// Pages that can't be read aren't tried again, unless told so.
	cache.touch({ texture, 2, 0, 0 }, 100);
	cache.take_requests(100, 16, pages);
	REQUIRE(pages.size() == 1);
	cache.cancel(pages[0], true);
	cache.touch({ texture, 2, 0, 0 }, 101);
	cache.take_requests(101, 16, pages);
	REQUIRE(pages.size() == 1);
	cache.cancel(pages[0], false);
	cache.touch({ texture, 2, 0, 0 }, 102);
	CHECK(cache.get_pending_count() == 0);
}

TEST_CASE("[TexturePageCache] New pages fade in") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(8, 8);
	LocalVector<Tile> tiles;
	const uint32_t texture = cache.add_texture(pool, 256, 256, tiles);
	cache.touch({ texture, 0, 1, 1 }, 1);
	REQUIRE(_load(cache, 1) == 1);
	CHECK(_find(cache, texture, 0, 1, 1).fade == 0.0f);
	CHECK(cache.get_pending_count() == 1);
	cache.update(2, 0.25f);
	CHECK(_find(cache, texture, 0, 1, 1).fade == doctest::Approx(0.25f).epsilon(0.001));
	cache.update(3, 1.0f);
	CHECK(_find(cache, texture, 0, 1, 1).fade == 1.0f);
	CHECK(cache.get_pending_count() == 0);
}

TEST_CASE("[TexturePageCache] A view that needs too many pages gets coarser ones") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(8, 8);
	LocalVector<Tile> tiles;
	const uint32_t texture = cache.add_texture(pool, 4096, 4096, tiles);
	uint64_t frame = 1;
	for (; frame < 600; frame++) {
		for (uint32_t i = 0; i < 1024; i++) {
			cache.touch({ texture, 0, uint16_t(i % 32), uint16_t(i / 32) }, frame);
		}
		_load(cache, frame);
		cache.update(frame, 1.0f);
	}
	CHECK(cache.get_mip_bias(pool) == 3);
	for (uint32_t i = 0; i < 1024; i++) {
		CHECK(_find(cache, texture, 0, i % 32, i / 32).mip <= 3);
	}
	// Once it needs little, the full resolution comes back.
	for (; frame < 1200; frame++) {
		cache.touch({ texture, 0, 3, 3 }, frame);
		_load(cache, frame);
		cache.update(frame, 1.0f);
	}
	CHECK(cache.get_mip_bias(pool) == 0);
	CHECK(_find(cache, texture, 0, 3, 3).mip == 0);
}

TEST_CASE("[TexturePageCache] Full resolution comes back when most tiles belong to small mips") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(16, 16);
	LocalVector<Tile> tiles;
	LocalVector<uint32_t> textures;
	for (int i = 0; i < 30; i++) {
		textures.push_back(cache.add_texture(pool, 4096, 4096, tiles));
	}
	uint64_t frame = 1;
	for (; frame < 600; frame++) {
		for (uint32_t texture : textures) {
			for (uint32_t i = 0; i < 64; i++) {
				cache.touch({ texture, 0, uint16_t(i % 8 * 4), uint16_t(i / 8 * 4) }, frame);
			}
		}
		_load(cache, frame);
		cache.update(frame, 1.0f);
	}
	CHECK(cache.get_mip_bias(pool) > 0);
	for (; frame < 1500; frame++) {
		cache.touch({ textures[0], 0, 3, 3 }, frame);
		_load(cache, frame);
		cache.update(frame, 1.0f);
	}
	CHECK(cache.get_mip_bias(pool) == 0);
}

TEST_CASE("[TexturePageCache] Removed textures give back their tiles and table") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(4, 4);
	LocalVector<Tile> tiles;
	uint32_t table_size = 0;
	for (int i = 0; i < 20; i++) {
		const uint32_t texture = cache.add_texture(pool, 1024, 1024, tiles);
		REQUIRE(texture != TexturePageCache::INVALID_TEXTURE);
		cache.touch({ texture, 0, 1, 1 }, i * 100 + 1);
		LocalVector<Page> pages;
		cache.take_requests(i * 100 + 1, 2, pages);
		REQUIRE(pages.size() == 2);
		Tile tile;
		CHECK(cache.commit(pages[0], i * 100 + 1, tile));
		if (i == 0) {
			table_size = cache.get_table().size();
		}
		// One page is loaded and fading, one on its way and one still waiting.
		cache.remove_texture(texture);
		CHECK(cache.get_pending_count() == 0);
	}
	CHECK(cache.get_table().size() == table_size);
	// Too many for the pool.
	CHECK(cache.add_texture(pool, 1024, 1024, tiles) != TexturePageCache::INVALID_TEXTURE);
	CHECK(cache.add_texture(pool, 1024, 1024, tiles) != TexturePageCache::INVALID_TEXTURE);
	CHECK(cache.add_texture(pool, 1024, 1024, tiles) == TexturePageCache::INVALID_TEXTURE);
}

TEST_CASE("[TexturePageCache] The changed parts of the table are all reported") {
	TexturePageCache cache;
	const uint32_t pool = cache.add_pool(16, 16);
	LocalVector<Tile> tiles;
	LocalVector<uint32_t> copy;
	LocalVector<TexturePageCache::Range> ranges;
	uint32_t textures[3];
	for (uint32_t i = 0; i < 60; i++) {
		if (i % 20 == 0) {
			textures[i / 20] = cache.add_texture(pool, 4096, 4096, tiles);
		}
		cache.touch({ textures[i / 20], 0, uint16_t(i % 7 * 4), uint16_t(i % 5 * 6) }, i + 1);
		_load(cache, i + 1);
		cache.update(i + 1, 0.3f);

		copy.resize_initialized(cache.get_table().size());
		cache.take_dirty_ranges(ranges);
		uint32_t words = 0;
		for (const TexturePageCache::Range &range : ranges) {
			for (uint32_t j = range.from; j < range.to; j++) {
				copy[j] = cache.get_table()[j];
			}
			words += range.to - range.from;
		}
		CHECK(words < 8192);
		CHECK(memcmp(copy.ptr(), cache.get_table().ptr(), copy.size() * sizeof(uint32_t)) == 0);
	}
	cache.update(100, 1.0f);
	cache.take_dirty_ranges(ranges);
	cache.take_dirty_ranges(ranges);
	CHECK(ranges.is_empty());
}

} // namespace TestTexturePageCache
