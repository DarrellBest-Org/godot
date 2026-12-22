/**************************************************************************/
/*  texture_page_cache.cpp                                                  */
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

#include "texture_page_cache.h"

#include "core/math/math_funcs.h"
#include "core/math/math_funcs_binary.h"
#include "core/templates/sort_array.h"

static constexpr uint32_t PAGE_SIZE_LOG2 = 7;
static_assert(1u << PAGE_SIZE_LOG2 == TexturePageCache::PAGE_SIZE);
static_assert(TexturePageCache::MIN_TEXTURE_SIZE_LOG2 == PAGE_SIZE_LOG2);

// The mip bias of a pool changes at most this often, so that the feedback can catch up.
static constexpr uint64_t MIP_BIAS_FRAMES = TexturePageCache::KEEP_FRAMES;
static constexpr uint32_t MAX_MIP_BIAS = 7;

bool TexturePageCache::is_size_supported(uint32_t p_width, uint32_t p_height) {
	if (!Math::is_power_of_2(p_width) || !Math::is_power_of_2(p_height)) {
		return false;
	}
	const uint32_t smallest = MIN(p_width, p_height);
	const uint32_t largest = MAX(p_width, p_height);
	return smallest >= (1u << MIN_TEXTURE_SIZE_LOG2) && largest <= (1u << MAX_TEXTURE_SIZE_LOG2) && largest / smallest <= (1u << MAX_ASPECT_LOG2);
}

uint32_t TexturePageCache::get_mip_count(uint32_t p_width, uint32_t p_height) {
	return Math::get_shift_from_power_of_2(MIN(p_width, p_height)) - SMALLEST_MIP_SIZE_LOG2 + 1;
}

uint32_t TexturePageCache::get_first_single_page_mip(uint32_t p_width, uint32_t p_height) {
	return Math::get_shift_from_power_of_2(MAX(p_width, p_height)) - PAGE_SIZE_LOG2;
}

// All mips have a square of entries with the size of the longer side, which makes it easy to compute where one starts.
uint32_t TexturePageCache::_get_table_size(uint32_t p_width_log2, uint32_t p_height_log2) {
	const uint32_t side_log2 = MAX(p_width_log2, p_height_log2) - PAGE_SIZE_LOG2;
	const uint32_t mips = MIN(p_width_log2, p_height_log2) - SMALLEST_MIP_SIZE_LOG2 + 1;
	const uint32_t mips_with_squares = ((4u << (2 * side_log2)) - 1) / 3; // Down to a single page.
	return mips_with_squares + mips - (side_log2 + 1);
}

uint32_t TexturePageCache::_get_page_index(const Texture &p_texture, uint32_t p_mip, uint32_t p_x, uint32_t p_y) {
	const uint32_t side_log2 = MAX(p_texture.width_log2, p_texture.height_log2) - PAGE_SIZE_LOG2;
	const uint32_t square_mip = MIN(p_mip, side_log2);
	const uint32_t mip_start = ((4u << (2 * side_log2)) - (4u << (2 * (side_log2 - square_mip)))) / 3 + (p_mip - square_mip);
	return mip_start + (p_y << (side_log2 - square_mip)) + p_x;
}

void TexturePageCache::_set_table(uint32_t p_index, uint32_t p_value) {
	if (table[p_index] != p_value) {
		table[p_index] = p_value;
		dirty_blocks[p_index / DIRTY_BLOCK_SIZE] = true;
		dirty = true;
	}
}

void TexturePageCache::_resize_table(uint32_t p_size) {
	table.resize_initialized(p_size);
	dirty_blocks.resize_initialized(Math::division_round_up(p_size, DIRTY_BLOCK_SIZE));
}

void TexturePageCache::_set_fade(uint32_t p_tile, float p_amount) {
	for (const Pool &pool : pools) {
		if (p_tile >= pool.first_tile && p_tile < pool.first_tile + pool.tile_count) {
			const uint32_t local = p_tile - pool.first_tile;
			_set_table(p_tile, (local % pool.columns) | (local / pool.columns) << 8 | uint32_t(CLAMP(p_amount, 0.0f, 1.0f) * 65535.0f) << 16);
			return;
		}
	}
}

uint32_t TexturePageCache::add_pool(uint32_t p_columns, uint32_t p_rows) {
	ERR_FAIL_COND_V(p_columns == 0 || p_rows == 0 || p_columns > MAX_POOL_COLUMNS || p_rows > MAX_POOL_COLUMNS, UINT32_MAX);
	ERR_FAIL_COND_V(tiles.size() + p_columns * p_rows > MAX_TILES, UINT32_MAX);
	Pool pool;
	pool.first_tile = tiles.size();
	pool.tile_count = p_columns * p_rows;
	pool.columns = p_columns;
	tiles.resize(tiles.size() + pool.tile_count);
	for (uint32_t i = pool.tile_count; i > 0; i--) {
		pool.free_tiles.push_back(pool.first_tile + i - 1);
	}
	pools.push_back(pool);
	return pools.size() - 1;
}

uint32_t TexturePageCache::add_texture(uint32_t p_pool, uint32_t p_width, uint32_t p_height, LocalVector<Tile> &r_tiles) {
	ERR_FAIL_UNSIGNED_INDEX_V(p_pool, pools.size(), INVALID_TEXTURE);
	ERR_FAIL_COND_V(!is_size_supported(p_width, p_height), INVALID_TEXTURE);
	r_tiles.clear();

	Texture texture;
	texture.used = true;
	texture.pool = p_pool;
	texture.width_log2 = Math::get_shift_from_power_of_2(p_width);
	texture.height_log2 = Math::get_shift_from_power_of_2(p_height);
	texture.mips = get_mip_count(p_width, p_height);
	texture.first_single_page_mip = get_first_single_page_mip(p_width, p_height);

	Pool &pool = pools[p_pool];
	const uint32_t pinned_count = texture.mips - texture.first_single_page_mip;
	if (pool.free_tiles.size() < pinned_count) {
		for (uint32_t i = pool.first_tile; i < pool.first_tile + pool.tile_count && pool.free_tiles.size() < pinned_count; i++) {
			if (tiles[i].used && !tiles[i].pinned) {
				_evict(i);
			}
		}
		if (pool.free_tiles.size() < pinned_count) {
			return INVALID_TEXTURE;
		}
	}

	const uint32_t size = _get_table_size(texture.width_log2, texture.height_log2);
	texture.pages.resize(size);
	LocalVector<uint32_t> *free_ranges = free_table_ranges.getptr(size);
	if (free_ranges && !free_ranges->is_empty()) {
		texture.table_offset = (*free_ranges)[free_ranges->size() - 1];
		free_ranges->resize(free_ranges->size() - 1);
	} else {
		texture.table_offset = table.size();
		_resize_table(table.size() + Math::division_round_up(size, TABLE_ALIGNMENT) * TABLE_ALIGNMENT);
	}

	uint32_t index;
	if (free_textures.is_empty()) {
		index = textures.size();
		textures.push_back(texture);
	} else {
		index = free_textures[free_textures.size() - 1];
		free_textures.resize(free_textures.size() - 1);
		textures[index] = texture;
	}

	// Coarser than any mip, so that the pages below take over all of the entries.
	for (uint32_t i = 0; i < size; i++) {
		_set_table(texture.table_offset + i, _make_entry(0, 0xF));
	}
	for (uint32_t mip = texture.first_single_page_mip; mip < texture.mips; mip++) {
		const uint32_t tile = pool.free_tiles[pool.free_tiles.size() - 1];
		pool.free_tiles.resize(pool.free_tiles.size() - 1);
		const Page page = { index, uint8_t(mip), 0, 0 };
		_place(textures[index], page, tile, true);
		pool.pinned_count++;
		_set_fade(tile, 1.0f);
		const uint32_t local = tile - pool.first_tile;
		r_tiles.push_back({ local % pool.columns, local / pool.columns });
	}
	return index;
}

void TexturePageCache::remove_texture(uint32_t p_texture) {
	Texture *texture = _get_texture(p_texture);
	ERR_FAIL_NULL(texture);
	Pool &pool = pools[texture->pool];
	for (const PageData &page : texture->pages) {
		if (page.tile != NO_TILE) {
			pool.pinned_count -= tiles[page.tile].pinned ? 1 : 0;
			tiles[page.tile] = TileData();
			pool.free_tiles.push_back(page.tile);
			for (uint32_t i = 0; i < fading.size(); i++) {
				if (fading[i].tile == page.tile) {
					fading.remove_at_unordered(i);
					break;
				}
			}
		}
		if (page.state == PAGE_LOADING) {
			loading_count--;
			pool.loading_count--;
		}
	}
	for (uint32_t i = 0; i < requested.size();) {
		if (requested[i].texture == p_texture) {
			requested.remove_at_unordered(i);
		} else {
			i++;
		}
	}
	free_table_ranges[texture->pages.size()].push_back(texture->table_offset);
	*texture = Texture();
	free_textures.push_back(p_texture);
}

void TexturePageCache::_redirect(const Texture &p_texture, const Page &p_page, uint32_t p_entry, uint32_t p_old_entry) {
	for (int mip = p_page.mip; mip >= 0; mip--) {
		const uint32_t shift = p_page.mip - mip;
		const uint32_t columns = _get_columns(p_texture, mip);
		const uint32_t rows = _get_rows(p_texture, mip);
		const uint32_t from_x = p_page.x << shift;
		const uint32_t from_y = p_page.y << shift;
		const uint32_t to_x = MIN(from_x + (1u << shift), columns);
		const uint32_t to_y = MIN(from_y + (1u << shift), rows);
		for (uint32_t y = from_y; y < to_y; y++) {
			const uint32_t row = p_texture.table_offset + _get_page_index(p_texture, mip, 0, y);
			for (uint32_t x = from_x; x < to_x; x++) {
				const uint32_t old = table[row + x];
				if (p_old_entry == UINT32_MAX ? (old >> 16) > p_page.mip : old == p_old_entry) {
					_set_table(row + x, p_entry);
				}
			}
		}
	}
}

void TexturePageCache::_place(Texture &p_texture, const Page &p_page, uint32_t p_tile, bool p_pinned) {
	PageData &data = p_texture.pages[_get_page_index(p_texture, p_page.mip, p_page.x, p_page.y)];
	data.tile = p_tile;
	data.state = PAGE_LOADED;
	tiles[p_tile].page = p_page;
	tiles[p_tile].used = true;
	tiles[p_tile].pinned = p_pinned;
	p_texture.loaded_count++;
	_redirect(p_texture, p_page, _make_entry(p_tile, p_page.mip), UINT32_MAX);
}

void TexturePageCache::_evict(uint32_t p_tile) {
	const Page page = tiles[p_tile].page;
	Texture &texture = textures[page.texture];
	PageData &data = texture.pages[_get_page_index(texture, page.mip, page.x, page.y)];
	data.tile = NO_TILE;
	data.state = PAGE_ABSENT;
	texture.loaded_count--;

	// The mips with a single page are always there, so this isn't the last one.
	const uint32_t parent = table[texture.table_offset + _get_page_index(texture, page.mip + 1, page.x >> 1, page.y >> 1)];
	_redirect(texture, page, parent, _make_entry(p_tile, page.mip));

	for (uint32_t i = 0; i < fading.size(); i++) {
		if (fading[i].tile == p_tile) {
			fading.remove_at_unordered(i);
			break;
		}
	}
	tiles[p_tile] = TileData();
	pools[texture.pool].free_tiles.push_back(p_tile);
}

void TexturePageCache::touch(const Page &p_page, uint64_t p_frame) {
	Texture *texture = _get_texture(p_page.texture);
	if (!texture) {
		return;
	}
	const uint32_t bias = pools[texture->pool].mip_bias;
	uint32_t x = p_page.x;
	uint32_t y = p_page.y;
	for (uint32_t mip = p_page.mip; mip < texture->first_single_page_mip; mip++, x >>= 1, y >>= 1) {
		if (mip < bias) {
			continue;
		}
		if (x >= _get_columns(*texture, mip) || y >= _get_rows(*texture, mip)) {
			return; // Not from this texture.
		}
		PageData &data = texture->pages[_get_page_index(*texture, mip, x, y)];
		if (data.last_seen_frame == p_frame) {
			return; // So were all the coarser ones.
		}
		data.last_seen_frame = p_frame;
		if (data.state == PAGE_ABSENT) {
			data.state = PAGE_REQUESTED;
			requested.push_back({ p_page.texture, uint8_t(mip), uint16_t(x), uint16_t(y) });
		}
	}
}

void TexturePageCache::take_requests(uint64_t p_frame, uint32_t p_max_count, LocalVector<Page> &r_pages) {
	r_pages.clear();
	uint32_t kept = 0;
	for (const Page &page : requested) {
		const Texture &texture = textures[page.texture];
		PageData &data = textures[page.texture].pages[_get_page_index(texture, page.mip, page.x, page.y)];
		if (data.last_seen_frame + KEEP_FRAMES < p_frame || page.mip < pools[texture.pool].mip_bias) {
			data.state = PAGE_ABSENT; // The camera has moved on.
		} else {
			requested[kept++] = page;
		}
	}
	requested.resize(kept);
	if (requested.is_empty() || p_max_count == 0) {
		return;
	}

	// The coarsest pages cover most of the screen. Pages of one texture stay together, as they come from the same file.
	struct Compare {
		bool operator()(const Page &p_a, const Page &p_b) const {
			if (p_a.mip != p_b.mip) {
				return p_a.mip < p_b.mip;
			}
			if (p_a.texture != p_b.texture) {
				return p_a.texture > p_b.texture;
			}
			return p_a.y != p_b.y ? p_a.y > p_b.y : p_a.x > p_b.x;
		}
	};
	requested.sort_custom<Compare>();
	uint32_t first_kept = requested.size();
	for (uint32_t i = requested.size(); i > 0; i--) {
		const Page page = requested[i - 1];
		Texture &texture = textures[page.texture];
		Pool &pool = pools[texture.pool];
		// Don't read what there is no room for.
		if (r_pages.size() < p_max_count && pool.loading_count < pool.free_tiles.size() + pool.old_tiles.size()) {
			texture.pages[_get_page_index(texture, page.mip, page.x, page.y)].state = PAGE_LOADING;
			loading_count++;
			pool.loading_count++;
			r_pages.push_back(page);
		} else {
			requested[--first_kept] = page;
		}
	}
	for (uint32_t i = first_kept; i < requested.size(); i++) {
		requested[i - first_kept] = requested[i];
	}
	requested.resize(requested.size() - first_kept);
}

bool TexturePageCache::_is_old(uint32_t p_tile, uint64_t p_frame) const {
	const TileData &tile = tiles[p_tile];
	if (!tile.used || tile.pinned) {
		return false;
	}
	const Texture &texture = textures[tile.page.texture];
	return texture.pages[_get_page_index(texture, tile.page.mip, tile.page.x, tile.page.y)].last_seen_frame + KEEP_FRAMES < p_frame;
}

uint32_t TexturePageCache::_find_tile(Pool &p_pool, uint64_t p_frame) {
	while (p_pool.free_tiles.is_empty()) {
		if (p_pool.old_tiles.is_empty()) {
			return NO_TILE;
		}
		const uint32_t tile = p_pool.old_tiles[p_pool.old_tiles.size() - 1];
		p_pool.old_tiles.resize(p_pool.old_tiles.size() - 1);
		if (_is_old(tile, p_frame)) { // It may have been seen again.
			_evict(tile);
		}
	}
	const uint32_t tile = p_pool.free_tiles[p_pool.free_tiles.size() - 1];
	p_pool.free_tiles.resize(p_pool.free_tiles.size() - 1);
	return tile;
}

bool TexturePageCache::commit(const Page &p_page, uint64_t p_frame, Tile &r_tile) {
	Texture *texture = _get_texture(p_page.texture);
	ERR_FAIL_NULL_V(texture, false);
	PageData &data = texture->pages[_get_page_index(*texture, p_page.mip, p_page.x, p_page.y)];
	ERR_FAIL_COND_V(data.state != PAGE_LOADING, false);
	Pool &pool = pools[texture->pool];
	const uint32_t tile = _find_tile(pool, p_frame);
	if (tile == NO_TILE) {
		cancel(p_page, true);
		return false;
	}
	loading_count--;
	pool.loading_count--;
	_place(*texture, p_page, tile, false);
	_set_fade(tile, 0.0f);
	fading.push_back({ tile, 0.0f });
	const uint32_t local = tile - pool.first_tile;
	r_tile = { local % pool.columns, local / pool.columns };
	return true;
}

void TexturePageCache::cancel(const Page &p_page, bool p_retry) {
	Texture *texture = _get_texture(p_page.texture);
	ERR_FAIL_NULL(texture);
	PageData &data = texture->pages[_get_page_index(*texture, p_page.mip, p_page.x, p_page.y)];
	ERR_FAIL_COND(data.state != PAGE_LOADING);
	data.state = p_retry ? PAGE_ABSENT : PAGE_FAILED;
	loading_count--;
	pools[texture->pool].loading_count--;
}

void TexturePageCache::_count_tiles(Pool &p_pool, uint64_t p_frame) {
	struct OldTile {
		uint64_t last_seen_frame = 0;
		uint32_t mip = 0;
		uint32_t tile = 0;
		// Coarse pages are seen whenever one of their parts is, so they are never older than those. The last one goes first.
		bool operator<(const OldTile &p_other) const {
			if (last_seen_frame != p_other.last_seen_frame) {
				return last_seen_frame > p_other.last_seen_frame;
			}
			return mip != p_other.mip ? mip > p_other.mip : tile < p_other.tile;
		}
	};
	LocalVector<OldTile> old_tiles;
	for (uint32_t i = p_pool.first_tile; i < p_pool.first_tile + p_pool.tile_count; i++) {
		if (_is_old(i, p_frame)) {
			const Page &page = tiles[i].page;
			const Texture &texture = textures[page.texture];
			old_tiles.push_back({ texture.pages[_get_page_index(texture, page.mip, page.x, page.y)].last_seen_frame, page.mip, i });
		}
	}
	p_pool.seen_count += p_pool.tile_count - p_pool.pinned_count - p_pool.free_tiles.size() - old_tiles.size() + p_pool.loading_count;
	old_tiles.sort();
	p_pool.old_tiles.clear();
	for (const OldTile &old_tile : old_tiles) {
		p_pool.old_tiles.push_back(old_tile.tile);
	}
}

void TexturePageCache::_update_mip_bias(Pool &p_pool, uint64_t p_frame) {
	if (p_frame < p_pool.mip_bias_frame + MIP_BIAS_FRAMES) {
		return;
	}
	// Tiles that are always in use don't depend on the bias.
	const uint32_t available = p_pool.tile_count - p_pool.pinned_count;
	// One mip more takes up to four times the pages. The gap in between keeps the bias from going back and forth.
	if (p_pool.seen_count > available && p_pool.mip_bias < MAX_MIP_BIAS) {
		p_pool.mip_bias++;
		p_pool.mip_bias_frame = p_frame;
	} else if (p_pool.mip_bias > 0 && (p_pool.seen_count == 0 || p_pool.seen_count * 4 < available)) {
		p_pool.mip_bias--;
		p_pool.mip_bias_frame = p_frame;
	}
}

void TexturePageCache::update(uint64_t p_frame, float p_step) {
	for (uint32_t i = 0; i < fading.size();) {
		Fade &fade = fading[i];
		fade.amount = MIN(fade.amount + p_step, 1.0f);
		_set_fade(fade.tile, fade.amount);
		if (fade.amount == 1.0f) {
			fading.remove_at_unordered(i);
		} else {
			i++;
		}
	}

	// Counting takes a look at every tile, and the feedback only arrives every few frames.
	if (p_frame % 8 != 0) {
		return;
	}
	for (Pool &pool : pools) {
		pool.seen_count = 0;
	}
	for (const Page &page : requested) {
		pools[textures[page.texture].pool].seen_count++;
	}
	for (Pool &pool : pools) {
		_count_tiles(pool, p_frame);
		_update_mip_bias(pool, p_frame);
	}
}

uint32_t TexturePageCache::get_shader_info(uint32_t p_texture) const {
	ERR_FAIL_UNSIGNED_INDEX_V(p_texture, textures.size(), 0);
	const Texture &texture = textures[p_texture];
	return (texture.table_offset / TABLE_ALIGNMENT) << 8 | texture.height_log2 << 4 | texture.width_log2;
}

void TexturePageCache::take_dirty_ranges(LocalVector<Range> &r_ranges) {
	r_ranges.clear();
	if (!dirty) {
		return;
	}
	dirty = false;
	for (uint32_t i = 0; i < dirty_blocks.size(); i++) {
		if (!dirty_blocks[i]) {
			continue;
		}
		dirty_blocks[i] = false;
		const uint32_t from = i * DIRTY_BLOCK_SIZE;
		const uint32_t to = MIN(from + DIRTY_BLOCK_SIZE, table.size());
		if (!r_ranges.is_empty() && r_ranges[r_ranges.size() - 1].to == from) {
			r_ranges[r_ranges.size() - 1].to = to;
		} else {
			r_ranges.push_back({ from, to });
		}
	}
}

TexturePageCache::TexturePageCache() {
	_resize_table(MAX_TILES + 1);
	static_assert((MAX_TILES + 1) % TABLE_ALIGNMENT == 0);
}
