/**************************************************************************/
/*  virtual_textures.cpp                                                    */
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

#include "virtual_textures.h"

#include "core/config/engine.h"
#include "core/config/project_settings.h"

using namespace RendererRD;

static constexpr uint32_t MAX_PAGES_PER_JOB = 16;
static constexpr uint32_t MAX_UPLOADS_PER_FRAME = 64;

bool VirtualTextures::is_enabled_in_project() {
	// The feedback is the only way to know which pages are seen.
	return GLOBAL_GET("rendering/textures/streaming/enabled") && GLOBAL_GET("rendering/textures/streaming/gpu_feedback") && int(GLOBAL_GET("rendering/textures/streaming/virtual_texture_size")) > 0;
}

void VirtualTextures::enable() {
	min_size = GLOBAL_GET("rendering/textures/streaming/virtual_texture_size");
	pool_bytes = uint64_t(MAX(1, (int)GLOBAL_GET("rendering/textures/streaming/virtual_texture_pool_mb"))) * 1024 * 1024;
	max_jobs = MAX(1, (int)GLOBAL_GET("rendering/textures/streaming/max_concurrent_loads"));
}

int VirtualTextures::_find_or_create_pool(RD::DataFormat p_format, RD::DataFormat p_format_srgb, const RD::TextureView &p_view, uint64_t p_page_bytes) {
	for (uint32_t i = 0; i < pools.size(); i++) {
		if (pools[i].format == p_format && pools[i].format_srgb == p_format_srgb && pools[i].view == p_view) {
			return i;
		}
	}

	RD *rd = RD::get_singleton();
	const uint32_t max_columns = MIN(rd->limit_get(RD::LIMIT_MAX_TEXTURE_SIZE_2D) / TexturePageCache::TILE_SIZE, uint64_t(TexturePageCache::MAX_POOL_COLUMNS));
	const uint32_t tile_count = MAX(pool_bytes / p_page_bytes, 16u);
	const uint32_t columns = CLAMP(uint32_t(Math::ceil(Math::sqrt((float)tile_count))), 1u, max_columns);
	const uint32_t rows = CLAMP(tile_count / columns, 1u, max_columns);

	Pool pool;
	pool.format = p_format;
	pool.format_srgb = p_format_srgb;
	pool.view = p_view;
	pool.index = cache.add_pool(columns, rows);
	if (pool.index == UINT32_MAX) {
		pools.push_back(pool); // To not try again for each texture.
		ERR_FAIL_V_MSG(-1, "Too many virtual texture pages. Lower \"rendering/textures/streaming/virtual_texture_pool_mb\".");
	}

	RD::TextureFormat format;
	format.format = p_format;
	format.width = columns * TexturePageCache::TILE_SIZE;
	format.height = rows * TexturePageCache::TILE_SIZE;
	format.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
	if (p_format_srgb != RD::DATA_FORMAT_MAX) {
		format.shareable_formats.push_back(p_format);
		format.shareable_formats.push_back(p_format_srgb);
	}
	pool.texture = rd->texture_create(format, p_view);
	if (pool.texture.is_valid()) {
		rd->set_resource_name(pool.texture, "Virtual Texture Pool");
		if (p_format_srgb != RD::DATA_FORMAT_MAX) {
			RD::TextureView view = p_view;
			view.format_override = p_format_srgb;
			pool.texture_srgb = rd->texture_create_shared(view, pool.texture);
		}
		pool.bytes = p_page_bytes * columns * rows;
		memory += pool.bytes;
	}
	// Also kept if it failed, to not try again for each texture.
	pools.push_back(pool);
	return pools.size() - 1;
}

uint32_t VirtualTextures::add_texture(const RenderingServerTypes::TextureStreamingSource &p_source, Image::Format p_file_format, Image::Format p_image_format, RD::DataFormat p_format, RD::DataFormat p_format_srgb, const RD::TextureView &p_view) {
	if (min_size == 0 || !p_source.load_pages || p_source.small_pages.is_empty()) {
		return INVALID_TEXTURE;
	}
	if (p_file_format != p_image_format && (Image::is_format_compressed(p_file_format) || Image::is_format_compressed(p_image_format))) {
		return INVALID_TEXTURE;
	}
	Texture texture;
	texture.source = p_source;
	texture.source.small_pages.clear();
	texture.file_format = p_file_format;
	texture.image_format = p_image_format;
	Vector<Vector<uint8_t>> small_pages = p_source.small_pages;
	_convert_pages(texture, small_pages);
	texture.page_bytes = small_pages[0].size();

	RD::TextureView view = p_view;
	view.format_override = RD::DATA_FORMAT_MAX;
	const int pool_index = _find_or_create_pool(p_format, p_format_srgb, view, texture.page_bytes);
	if (pool_index < 0 || pools[pool_index].texture.is_null()) {
		return INVALID_TEXTURE;
	}

	LocalVector<TexturePageCache::Tile> tiles;
	const uint32_t index = cache.add_texture(pools[pool_index].index, p_source.width, p_source.height, tiles);
	if (index == INVALID_TEXTURE) {
		WARN_PRINT_ONCE("There are too many virtual textures for the size of their pool, so some are streamed as whole mipmaps. Raise \"rendering/textures/streaming/virtual_texture_pool_mb\".");
		return INVALID_TEXTURE;
	}
	if ((int)tiles.size() != small_pages.size()) {
		cache.remove_texture(index);
		ERR_FAIL_V(INVALID_TEXTURE);
	}
	LocalVector<Upload> uploads;
	for (uint32_t i = 0; i < tiles.size(); i++) {
		uploads.push_back({ tiles[i], small_pages[i] });
	}
	_upload(pools[pool_index], uploads);

	if (index >= textures.size()) {
		textures.resize(index + 1);
	}
	texture.pool = pool_index;
	textures[index] = texture;
	return index;
}

void VirtualTextures::remove_texture(uint32_t p_texture) {
	ERR_FAIL_UNSIGNED_INDEX(p_texture, textures.size());
	for (Job *job : running) {
		for (JobPart &part : job->parts) {
			if (part.index == p_texture) {
				part.index = INVALID_TEXTURE;
			}
		}
	}
	cache.remove_texture(p_texture);
	textures[p_texture] = Texture();
}

RID VirtualTextures::get_pool_texture(uint32_t p_texture, bool p_srgb) const {
	ERR_FAIL_UNSIGNED_INDEX_V(p_texture, textures.size(), RID());
	const Pool &pool = pools[textures[p_texture].pool];
	return p_srgb && pool.texture_srgb.is_valid() ? pool.texture_srgb : pool.texture;
}

void VirtualTextures::_upload(const Pool &p_pool, const LocalVector<Upload> &p_uploads) {
	if (p_uploads.is_empty()) {
		return;
	}
	RD *rd = RD::get_singleton();
	RD::TextureFormat format;
	format.format = p_pool.format;
	format.width = TexturePageCache::TILE_SIZE;
	format.height = TexturePageCache::TILE_SIZE;
	format.texture_type = RD::TEXTURE_TYPE_2D_ARRAY;
	format.array_layers = p_uploads.size();
	format.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
	Vector<Vector<uint8_t>> data;
	for (const Upload &upload : p_uploads) {
		data.push_back(upload.data);
	}
	const RID pages = rd->texture_create(format, RD::TextureView(), data);
	ERR_FAIL_COND(pages.is_null());
	const Vector3 size(TexturePageCache::TILE_SIZE, TexturePageCache::TILE_SIZE, 1);
	for (uint32_t i = 0; i < p_uploads.size(); i++) {
		const Vector3 to(p_uploads[i].tile.column * TexturePageCache::TILE_SIZE, p_uploads[i].tile.row * TexturePageCache::TILE_SIZE, 0);
		rd->texture_copy(pages, p_pool.texture, Vector3(), to, size, 0, 0, i, 0);
	}
	rd->free_rid(pages);
}

void VirtualTextures::_convert_pages(const Texture &p_texture, Vector<Vector<uint8_t>> &r_pages) {
	if (p_texture.file_format == p_texture.image_format) {
		return;
	}
	for (Vector<uint8_t> &page : r_pages) {
		const Ref<Image> image = Image::create_from_data(TexturePageCache::TILE_SIZE, TexturePageCache::TILE_SIZE, false, p_texture.file_format, page);
		image->convert(p_texture.image_format);
		page = image->get_data();
	}
}

void VirtualTextures::_load_job(void *p_job) {
	Job *job = static_cast<Job *>(p_job);
	for (JobPart &part : job->parts) {
		part.data = part.texture.source.load_pages(part.texture.source.path, part.pages, TexturePageCache::PAGE_SIZE, TexturePageCache::PAGE_BORDER);
		_convert_pages(part.texture, part.data);
	}
	MutexLock lock(job->owner->finished_mutex);
	job->owner->finished.push_back(job);
}

void VirtualTextures::_free_job(Job *p_job) {
	WorkerThreadPool::get_singleton()->wait_for_task_completion(p_job->task);
	running.erase(p_job);
	memdelete(p_job);
}

void VirtualTextures::_apply_finished_jobs(uint64_t p_frame) {
	LocalVector<Job *> ready;
	{
		MutexLock lock(finished_mutex);
		uint32_t kept = 0;
		uint32_t page_count = 0;
		for (Job *job : finished) {
			// A job is in the list a moment before its task ends. Waiting for it here could make this thread run other tasks.
			if (page_count < MAX_UPLOADS_PER_FRAME && WorkerThreadPool::get_singleton()->is_task_completed(job->task)) {
				for (const JobPart &part : job->parts) {
					page_count += part.pages.size();
				}
				ready.push_back(job);
			} else {
				finished[kept++] = job;
			}
		}
		finished.resize(kept);
	}
	if (ready.is_empty()) {
		return;
	}

	LocalVector<LocalVector<Upload>> uploads; // For each pool.
	uploads.resize(pools.size());
	for (Job *job : ready) {
		for (const JobPart &part : job->parts) {
			if (part.index == INVALID_TEXTURE) {
				continue;
			}
			const bool loaded = part.data.size() == part.pages.size();
			if (!loaded) {
				ERR_PRINT(vformat("Texture streaming: could not load parts of \"%s\". They keep a lower resolution.", part.texture.source.path));
			}
			for (int i = 0; i < part.pages.size(); i++) {
				const TexturePageCache::Page page = { part.index, part.pages[i].mip, part.pages[i].x, part.pages[i].y };
				TexturePageCache::Tile tile;
				if (!loaded || (uint64_t)part.data[i].size() != part.texture.page_bytes) {
					cache.cancel(page, false);
				} else if (cache.commit(page, p_frame, tile)) {
					uploads[part.texture.pool].push_back({ tile, part.data[i] });
				}
			}
		}
		_free_job(job);
	}
	for (uint32_t i = 0; i < pools.size(); i++) {
		_upload(pools[i], uploads[i]);
	}
}

void VirtualTextures::_start_jobs(uint64_t p_frame) {
	const uint32_t free_jobs = running.size() < max_jobs ? max_jobs - running.size() : 0;
	LocalVector<TexturePageCache::Page> pages;
	cache.take_requests(p_frame, free_jobs * MAX_PAGES_PER_JOB, pages);

	Job *job = nullptr;
	LocalVector<Job *> jobs;
	for (uint32_t i = 0; i < pages.size(); i++) {
		if (i % MAX_PAGES_PER_JOB == 0) {
			job = memnew(Job);
			job->owner = this;
			jobs.push_back(job);
		}
		// Pages of a texture come one after the other, except where the mip changes.
		const TexturePageCache::Page &page = pages[i];
		if (job->parts.is_empty() || job->parts[job->parts.size() - 1].index != page.texture) {
			JobPart part;
			part.index = page.texture;
			part.texture = textures[page.texture];
			job->parts.push_back(part);
		}
		job->parts[job->parts.size() - 1].pages.push_back({ page.mip, page.x, page.y });
	}
	for (Job *new_job : jobs) {
		running.push_back(new_job);
		new_job->task = WorkerThreadPool::get_singleton()->add_native_task(&VirtualTextures::_load_job, new_job, false, "VirtualTextures");
	}
}

void VirtualTextures::_update_table_buffer() {
	const LocalVector<uint32_t> &table = cache.get_table();
	LocalVector<TexturePageCache::Range> ranges;
	cache.take_dirty_ranges(ranges);
	RD *rd = RD::get_singleton();
	if (table.size() > table_buffer_size) {
		// Freeing the old one makes the renderer build its uniform set again.
		if (table_buffer.is_valid()) {
			rd->free_rid(table_buffer);
		}
		table_buffer_size = Math::next_power_of_2(table.size());
		table_buffer = rd->storage_buffer_create(table_buffer_size * sizeof(uint32_t));
		ranges.clear();
		ranges.push_back({ 0, table.size() });
	}
	for (const TexturePageCache::Range &range : ranges) {
		rd->buffer_update(table_buffer, range.from * sizeof(uint32_t), (range.to - range.from) * sizeof(uint32_t), table.ptr() + range.from);
	}
}

void VirtualTextures::begin_frame(uint64_t p_frame, float p_fade_step) {
	if (pools.is_empty()) {
		return;
	}
	cache.update(p_frame, p_fade_step);
	_apply_finished_jobs(p_frame);
	_start_jobs(p_frame);
	_update_table_buffer();
}

void VirtualTextures::get_texture_info(uint32_t p_texture, Dictionary &r_info) const {
	r_info["virtual"] = p_texture != INVALID_TEXTURE;
	if (p_texture != INVALID_TEXTURE) {
		r_info["resident_pages"] = cache.get_loaded_count(p_texture);
		r_info["resident_page_bytes"] = cache.get_loaded_count(p_texture) * textures[p_texture].page_bytes;
		r_info["page_mip_bias"] = cache.get_mip_bias(pools[textures[p_texture].pool].index);
	}
}

VirtualTextures::VirtualTextures() {
	// Shaders always have the binding.
	table_buffer_size = 4;
	const uint32_t empty[4] = {};
	table_buffer = RD::get_singleton()->storage_buffer_create(sizeof(empty), Span<uint8_t>(reinterpret_cast<const uint8_t *>(empty), sizeof(empty)));
}

VirtualTextures::~VirtualTextures() {
	for (Job *job : running) {
		WorkerThreadPool::get_singleton()->wait_for_task_completion(job->task);
		memdelete(job);
	}
	RD *rd = RD::get_singleton();
	for (const Pool &pool : pools) {
		if (pool.texture_srgb.is_valid()) {
			rd->free_rid(pool.texture_srgb);
		}
		if (pool.texture.is_valid()) {
			rd->free_rid(pool.texture);
		}
	}
	rd->free_rid(table_buffer);
}
