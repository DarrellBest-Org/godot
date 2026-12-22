/**************************************************************************/
/*  virtual_textures.h                                                      */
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

#include "core/object/worker_thread_pool.h"
#include "core/os/mutex.h"
#include "core/templates/local_vector.h"
#include "servers/rendering/rendering_device.h"
#include "servers/rendering/rendering_server_types.h"
#include "servers/rendering/storage/texture_page_cache.h"

namespace RendererRD {

// The video memory and the loading behind TexturePageCache: large textures of which only the pages on screen are loaded.
//
// Materials bind the pool that their texture has its pages in, and virtual_textures_inc.glsl does the rest. Part of
// TextureStreaming, which decides what becomes a virtual texture and passes on what the feedback saw.
//
// Everything here runs on the render thread, except _load_job().
class VirtualTextures {
public:
	static constexpr uint32_t INVALID_TEXTURE = TexturePageCache::INVALID_TEXTURE;
	// Set in the pixels of the feedback image that name a page. The others have a positive number there.
	static constexpr uint32_t PAGE_FLAG = 0x80000000;

private:
	struct Pool {
		RD::DataFormat format = RD::DATA_FORMAT_MAX;
		RD::DataFormat format_srgb = RD::DATA_FORMAT_MAX;
		RD::TextureView view;
		uint32_t index = 0; // In the page cache.
		RID texture;
		RID texture_srgb;
		uint64_t bytes = 0;
	};

	struct Texture {
		uint32_t pool = 0;
		uint64_t page_bytes = 0;
		RenderingServerTypes::TextureStreamingSource source;
		Image::Format file_format = Image::FORMAT_MAX;
		Image::Format image_format = Image::FORMAT_MAX; // In video memory.
	};

	struct JobPart {
		uint32_t index = INVALID_TEXTURE; // Invalid if the texture is gone.
		Texture texture;
		Vector<RenderingServerTypes::TextureStreamingPage> pages;
		Vector<Vector<uint8_t>> data; // Empty if loading failed.
	};

	struct Job {
		VirtualTextures *owner = nullptr;
		LocalVector<JobPart> parts;
		WorkerThreadPool::TaskID task = WorkerThreadPool::INVALID_TASK_ID;
	};

	struct Upload {
		TexturePageCache::Tile tile;
		Vector<uint8_t> data;
	};

	TexturePageCache cache;
	uint32_t min_size = 0;
	uint64_t pool_bytes = 0;
	uint32_t max_jobs = 4;

	LocalVector<Pool> pools;
	LocalVector<Texture> textures; // Indexed like in the page cache.
	uint64_t memory = 0;

	Mutex finished_mutex;
	LocalVector<Job *> finished;
	LocalVector<Job *> running;

	RID table_buffer;
	uint32_t table_buffer_size = 0; // In words.

	static void _load_job(void *p_job);
	static void _convert_pages(const Texture &p_texture, Vector<Vector<uint8_t>> &r_pages);
	void _free_job(Job *p_job);
	int _find_or_create_pool(RD::DataFormat p_format, RD::DataFormat p_format_srgb, const RD::TextureView &p_view, uint64_t p_page_bytes);
	void _upload(const Pool &p_pool, const LocalVector<Upload> &p_uploads);
	void _apply_finished_jobs(uint64_t p_frame);
	void _start_jobs(uint64_t p_frame);
	void _update_table_buffer();

public:
	// Whether games run with this project can have virtual textures. Also true in the editor, so that it can bake their shaders.
	static bool is_enabled_in_project();
	// Textures whose longer side is smaller aren't virtual. 0 if none are.
	int get_min_size() const { return min_size; }
	void enable();

	// Returns INVALID_TEXTURE if the texture can't be a virtual one. The formats are those of the image in the file, and of
	// the one that is made from it if the GPU doesn't support that. Only formats without compression can be converted.
	uint32_t add_texture(const RenderingServerTypes::TextureStreamingSource &p_source, Image::Format p_file_format, Image::Format p_image_format, RD::DataFormat p_format, RD::DataFormat p_format_srgb, const RD::TextureView &p_view);
	void remove_texture(uint32_t p_texture);

	RID get_pool_texture(uint32_t p_texture, bool p_srgb) const;
	uint32_t get_shader_info(uint32_t p_texture) const { return cache.get_shader_info(p_texture); }
	RID get_table_buffer() const { return table_buffer; }

	// p_page is what the shaders write to the feedback image.
	void touch(uint32_t p_texture, uint32_t p_page, uint64_t p_frame) {
		cache.touch({ p_texture, uint8_t((p_page >> 24) & 0xF), uint16_t(p_page & 0xFFF), uint16_t((p_page >> 12) & 0xFFF) }, p_frame);
	}

	// p_fade_step is the part of the time in which new pages fade in that has passed since the last frame.
	void begin_frame(uint64_t p_frame, float p_fade_step);

	uint64_t get_memory() const { return memory; }
	uint32_t get_pending() const { return cache.get_pending_count(); }
	void get_texture_info(uint32_t p_texture, Dictionary &r_info) const;

	VirtualTextures();
	~VirtualTextures();
};

} // namespace RendererRD
