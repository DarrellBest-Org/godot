/**************************************************************************/
/*  texture_streaming.h                                                     */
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
#include "servers/rendering/rendering_server_types.h"
#include "servers/rendering/storage/texture_streaming_solver.h"

namespace RendererRD {

// Keeps only the mips that the visible surfaces need in video memory, within a fixed budget.
//
// A streamed texture starts with its smallest mips (the tail). While render lists are built, the renderer
// reports how large each material's textures appear on screen (request()). Once per frame begin_frame()
// turns that into a target mip per texture, reads the missing data on worker threads and swaps in what has
// arrived. The TextureStorage RID never changes, only the RenderingDevice texture behind it.
//
// Everything here runs on the render thread, except _load_job().
class TextureStreaming {
public:
	// Identifies a registered texture. Stays safe to use after the texture is gone: it is then ignored.
	using Handle = uint64_t;
	static constexpr Handle INVALID_HANDLE = 0;

private:
	struct Job;

	struct Entry {
		RID texture;
		RenderingServerTypes::TextureStreamingSource source;
		uint32_t generation = 1;
		bool used = false;

		uint64_t chain_bytes[TextureStreamingSolver::MAX_MIPS] = {};
		uint8_t tail_mip = 0;
		uint8_t resident_mip = 0;
		uint8_t wanted_mip = 0;
		uint8_t target_mip = 0;
		bool pinned = false;
		bool failed = false; // The file could not be read.
		float texels_per_uv = 0.0f;
		float pixels_per_uv = 0.0f; // Largest request since the last begin_frame().
		float importance = 0.0f;
		uint64_t last_used_frame = 0;
		Job *job = nullptr;
	};

	struct Job {
		TextureStreaming *owner = nullptr;
		Handle handle = INVALID_HANDLE;
		RenderingServerTypes::TextureStreamingSource source;
		uint8_t mip = 0;
		WorkerThreadPool::TaskID task = WorkerThreadPool::INVALID_TASK_ID;
		RID loaded; // Temporary TextureStorage texture, null if loading failed.
	};

	bool enabled = false;
	uint64_t budget = 0;
	uint32_t tail_size = 128;
	float mip_bias = 0.0f;
	uint32_t max_jobs = 4;
	float unknown_uv_size = 4.0f;

	LocalVector<Entry> entries;
	LocalVector<uint32_t> free_entries;
	uint64_t frame = 1;
	bool dirty = false;

	Mutex finished_mutex;
	LocalVector<Job *> finished;
	LocalVector<Job *> running;

	uint64_t resident_bytes = 0;
	uint64_t wanted_bytes = 0;
	uint32_t pending = 0;

	Entry *_get(Handle p_handle);
	const Entry *_get(Handle p_handle) const { return const_cast<TextureStreaming *>(this)->_get(p_handle); }
	static void _load_job(void *p_job);
	void _apply_finished_jobs();
	bool _is_visible(const Entry &p_entry) const;
	void _update_wanted();
	void _update_targets();
	void _start_jobs();
	void _start_job(uint32_t p_index);
	void _free_job(Job *p_job);

public:
	// Largest side in pixels of the mips that are always resident, 0 when streaming is off.
	int get_tail_size() const { return enabled ? tail_size : 0; }

	Handle register_texture(RID p_texture, const RenderingServerTypes::TextureStreamingSource &p_source, Image::Format p_gpu_format, int p_resident_mip);
	void unregister_texture(Handle p_handle);
	void set_texture(Handle p_handle, RID p_texture); // The registration now belongs to another texture RID.

	// Called for every visible surface that samples the texture. p_pixels_per_uv is the length in screen
	// pixels of one unit of UV where the surface is closest to the camera.
	_FORCE_INLINE_ void request(Handle p_handle, float p_pixels_per_uv) {
		Entry *entry = _get(p_handle);
		if (entry) {
			entry->pixels_per_uv = MAX(entry->pixels_per_uv, p_pixels_per_uv);
			entry->last_used_frame = frame;
		}
	}

	// Always keep the full resolution, for uses that can't report what they need (UI, decals, sky, code that reads it back).
	void set_pinned(Handle p_handle, bool p_pinned);
	Ref<Image> load_full_image(Handle p_handle) const;

	// Size in meters assumed for one unit of UV when neither the mesh nor the material tells.
	float get_unknown_uv_size() const { return unknown_uv_size; }

	void begin_frame();

	void set_budget(uint64_t p_bytes);
	uint64_t get_budget() const { return enabled ? budget : 0; }
	uint64_t get_resident_bytes() const { return resident_bytes; }
	uint64_t get_wanted_bytes() const { return wanted_bytes; }
	uint32_t get_pending() const { return pending; }
	Dictionary get_texture_info(Handle p_handle) const;

	TextureStreaming();
	~TextureStreaming();
};

} // namespace RendererRD
