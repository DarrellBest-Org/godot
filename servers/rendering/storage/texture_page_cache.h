/**************************************************************************/
/*  texture_page_cache.h                                                    */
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

#include "core/templates/hash_map.h"
#include "core/templates/local_vector.h"
#include "core/typedefs.h"

// Keeps track of virtual textures: textures cut into square pages, of which only those that can be seen are in video
// memory. The pages of all textures with the same GPU format share the tiles of one large texture, the pool.
//
// Shaders find out where a page is through a table, an array of 32 bit words that this class keeps up to date and that the
// renderer copies to a storage buffer. It starts with one word per tile, then come the entries of the textures. The entry of
// a page that isn't loaded refers to the smallest part of the texture around it that is.
//
// Has no dependency on a rendering backend, so it can be unit tested on its own.
class TexturePageCache {
public:
	// In texels, and the same in all mips. Blocks of compressed formats must fit into all of them.
	static constexpr uint32_t PAGE_SIZE = 128;
	// Copy of the neighboring texels on each side, for filtering. Enough for the footprint of an 8x anisotropic sampler.
	static constexpr uint32_t PAGE_BORDER = 8;
	static constexpr uint32_t TILE_SIZE = PAGE_SIZE + 2 * PAGE_BORDER;

	static constexpr uint32_t MAX_TILES = 65535;
	static constexpr uint32_t MAX_POOL_COLUMNS = 255; // Rows too.
	static constexpr uint32_t MIN_TEXTURE_SIZE_LOG2 = 7;
	static constexpr uint32_t MAX_TEXTURE_SIZE_LOG2 = 14;
	static constexpr uint32_t SMALLEST_MIP_SIZE_LOG2 = 2; // One compressed block.
	static constexpr uint32_t MAX_ASPECT_LOG2 = 4;

	// A page wasn't seen for this many frames when its tile can be used for another one. The feedback needs some
	// frames to come around to every texture on screen.
	static constexpr uint64_t KEEP_FRAMES = 48;

	struct Page {
		uint32_t texture = 0;
		uint8_t mip = 0;
		uint16_t x = 0;
		uint16_t y = 0;
	};

	struct Tile {
		uint32_t column = 0;
		uint32_t row = 0;
	};

	// Textures need sides that are powers of two and a chain of mips.
	static bool is_size_supported(uint32_t p_width, uint32_t p_height);
	static uint32_t get_mip_count(uint32_t p_width, uint32_t p_height);
	// Mips from this one on have a single page. Those are always loaded.
	static uint32_t get_first_single_page_mip(uint32_t p_width, uint32_t p_height);

	uint32_t add_pool(uint32_t p_columns, uint32_t p_rows);

	// Returns INVALID_TEXTURE if the pool has no room for the mips that are always loaded. Otherwise, r_tiles gets where
	// they have to go, from the largest to the smallest one.
	static constexpr uint32_t INVALID_TEXTURE = UINT32_MAX;
	uint32_t add_texture(uint32_t p_pool, uint32_t p_width, uint32_t p_height, LocalVector<Tile> &r_tiles);
	void remove_texture(uint32_t p_texture);

	// The page was seen on screen in this frame. Asks for it, and for the ones it is a part of in the coarser mips.
	void touch(const Page &p_page, uint64_t p_frame);

	// Returns pages to load, those that improve the picture most first. They count as being loaded until commit() or cancel().
	void take_requests(uint64_t p_frame, uint32_t p_max_count, LocalVector<Page> &r_pages);
	// The data of a page is there. Returns false if no tile is free for it, or if the texture is gone.
	bool commit(const Page &p_page, uint64_t p_frame, Tile &r_tile);
	// p_retry tells whether the page may be asked for again.
	void cancel(const Page &p_page, bool p_retry);

	// Pages that were just loaded take over from the coarser ones over a while. p_step is the part of that time that has passed.
	void update(uint64_t p_frame, float p_step);

	// What shaders need to know about a texture. Never 0.
	uint32_t get_shader_info(uint32_t p_texture) const;

	const LocalVector<uint32_t> &get_table() const { return table; }
	struct Range {
		uint32_t from = 0;
		uint32_t to = 0; // Exclusive.
	};
	// The parts of the table that changed since the last call.
	void take_dirty_ranges(LocalVector<Range> &r_ranges);

	uint32_t get_pending_count() const { return requested.size() + loading_count + fading.size(); }
	uint32_t get_loaded_count(uint32_t p_texture) const { return textures[p_texture].loaded_count; }
	uint32_t get_page_count(uint32_t p_texture) const { return textures[p_texture].pages.size(); }
	uint32_t get_mip_bias(uint32_t p_pool) const { return pools[p_pool].mip_bias; }

	TexturePageCache();

private:
	static constexpr uint32_t NO_TILE = UINT32_MAX;
	static constexpr uint32_t TABLE_ALIGNMENT = 16;
	static constexpr uint32_t DIRTY_BLOCK_SIZE = 256;

	enum PageState : uint8_t {
		PAGE_ABSENT,
		PAGE_REQUESTED,
		PAGE_LOADING,
		PAGE_LOADED,
		PAGE_FAILED,
	};

	struct PageData {
		uint64_t last_seen_frame = 0;
		uint32_t tile = NO_TILE;
		PageState state = PAGE_ABSENT;
	};

	struct Texture {
		bool used = false;
		uint32_t pool = 0;
		uint32_t width_log2 = 0;
		uint32_t height_log2 = 0;
		uint32_t mips = 0;
		uint32_t first_single_page_mip = 0;
		uint32_t table_offset = 0;
		uint32_t loaded_count = 0;
		LocalVector<PageData> pages; // Same order as in the table.
	};

	struct TileData {
		Page page;
		bool used = false;
		bool pinned = false;
	};

	struct Pool {
		uint32_t first_tile = 0;
		uint32_t tile_count = 0;
		uint32_t pinned_count = 0;
		uint32_t columns = 0;
		LocalVector<uint32_t> free_tiles;
		LocalVector<uint32_t> old_tiles; // Not seen for long. The last one goes first.
		uint32_t loading_count = 0;
		// When the view needs more pages than there are tiles, all of them are taken from coarser mips.
		uint32_t mip_bias = 0;
		uint64_t mip_bias_frame = 0;
		uint32_t seen_count = 0;
	};

	struct Fade {
		uint32_t tile = 0;
		float amount = 0.0f;
	};

	LocalVector<Pool> pools;
	LocalVector<TileData> tiles;
	LocalVector<Texture> textures;
	LocalVector<uint32_t> free_textures;
	HashMap<uint32_t, LocalVector<uint32_t>> free_table_ranges; // By size.
	LocalVector<uint32_t> table;
	LocalVector<bool> dirty_blocks; // Of DIRTY_BLOCK_SIZE words each.
	bool dirty = false;

	LocalVector<Page> requested;
	uint32_t loading_count = 0;
	LocalVector<Fade> fading;

	static uint32_t _get_table_size(uint32_t p_width_log2, uint32_t p_height_log2);
	static uint32_t _get_page_index(const Texture &p_texture, uint32_t p_mip, uint32_t p_x, uint32_t p_y);
	static uint32_t _get_columns(const Texture &p_texture, uint32_t p_mip) { return 1u << (MAX(p_texture.width_log2, p_mip + 7) - p_mip - 7); }
	static uint32_t _get_rows(const Texture &p_texture, uint32_t p_mip) { return 1u << (MAX(p_texture.height_log2, p_mip + 7) - p_mip - 7); }
	static uint32_t _make_entry(uint32_t p_tile, uint32_t p_mip) { return p_tile | p_mip << 16; }

	void _set_table(uint32_t p_index, uint32_t p_value);
	void _resize_table(uint32_t p_size);
	void _set_fade(uint32_t p_tile, float p_amount);
	// Makes the entries of all pages that lie in this one refer to p_entry, if they refer to p_old_entry or, without one, to a coarser mip.
	void _redirect(const Texture &p_texture, const Page &p_page, uint32_t p_entry, uint32_t p_old_entry);
	uint32_t _find_tile(Pool &p_pool, uint64_t p_frame);
	bool _is_old(uint32_t p_tile, uint64_t p_frame) const;
	void _place(Texture &p_texture, const Page &p_page, uint32_t p_tile, bool p_pinned);
	void _evict(uint32_t p_tile);
	void _count_tiles(Pool &p_pool, uint64_t p_frame);
	void _update_mip_bias(Pool &p_pool, uint64_t p_frame);
	Texture *_get_texture(uint32_t p_texture) { return p_texture < textures.size() && textures[p_texture].used ? &textures[p_texture] : nullptr; }
};
