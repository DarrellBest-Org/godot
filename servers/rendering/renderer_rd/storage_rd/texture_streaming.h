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
#include "servers/rendering/renderer_rd/storage_rd/virtual_textures.h"
#include "servers/rendering/rendering_server_types.h"
#include "servers/rendering/storage/texture_streaming_feedback.h"
#include "servers/rendering/storage/texture_streaming_solver.h"

namespace RendererRD {

// Keeps only the mips that the visible surfaces need in video memory, within a fixed budget.
//
// A streamed texture starts with its smallest mips (the tail). While render lists are built, the renderer
// reports how large each material's textures appear on screen (request()). Once per frame begin_frame()
// turns that into a target mip per texture, reads the missing data on worker threads and swaps in what has
// arrived. Mips that are no longer needed are dropped on the GPU, without reading the file. The TextureStorage RID never changes, only the RenderingDevice texture behind it.
//
// The size on screen is an estimate: it can't tell what a custom shader does with the coordinates, or that
// a surface is hidden behind another. Renderers that support it also draw the scene into a small image where each
// pixel tells which texture it samples and how densely (add_feedback_material(), read_feedback()). That arrives a few
// frames later and then replaces the estimate.
//
// Large textures can be virtual: materials that support it then only load the parts of them that are on screen, see
// VirtualTextures. Other uses still get the whole mips from here.
//
// Everything here runs on the render thread, except _load_job().
class TextureStreaming {
public:
	// Identifies a registered texture. Stays safe to use after the texture is gone: it is then ignored.
	using Handle = uint64_t;
	static constexpr Handle INVALID_HANDLE = 0;

	// What the pixels of a feedback image refer to.
	struct FeedbackPass {
		uint64_t id = 0;
		float scale = 1.0f; // Size of its pixels in screen pixels.
		uint32_t material_count = 0;
		LocalVector<Handle> handles; // Indexed like the result of TextureStreamingFeedback::reduce().
	};

	// The feedback pass of one view. It is drawn in parts, one in each frame, so that no frame has to pay for all of it.
	struct FeedbackView {
		FeedbackPass pass; // Being drawn.
		uint32_t pass_number = 0; // Counts the passes of this view.
		uint32_t next_part = 0;
		uint64_t last_part_frame = 0; // 0 if there was none.
		uint64_t finished_frame = 0; // When the last whole pass was done, 0 if none was.
	};

	// Which parts of the pass to draw now.
	struct FeedbackParts {
		uint32_t first = 0;
		uint32_t count = 0;
		uint32_t turn = 0; // Which draws come first changes with each pass, so that the same one doesn't always end up on top.
		bool has(uint32_t p_hash) const { return (p_hash + turn) % FEEDBACK_PARTS - first < count; }
		bool has_last() const { return first + count == FEEDBACK_PARTS; }
	};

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
		// Finest mip that shaders show. Moves to its goal over the fade time: the finest one that is loaded, or the
		// one that will be the finest after an eviction that waits for the fade.
		float shown_mip = 0.0f;
		float fade_speed = 0.0f; // In mips per second.
		uint8_t fade_goal = 0;
		bool fading_out = false;
		bool pinned = false;
		bool failed = false; // The file could not be read.
		float texels_per_uv = 0.0f;
		// Lengths in screen pixels of one unit of UV. The largest one reported since the last begin_frame().
		float pixels_per_uv = 0.0f; // By views without feedback.
		float estimated_pixels_per_uv = 0.0f; // By views with feedback.
		float measured_pixels_per_uv[2] = {}; // By the feedback, in the current and the previous measuring period.
		uint64_t estimated_since = 0; // Frame from which on there were estimates but no feedback, 0 if there is feedback.
		bool confirmed = true;
		float importance = 0.0f;
		uint64_t last_used_frame = 0;
		uint32_t virtual_texture = VirtualTextures::INVALID_TEXTURE;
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
	bool feedback_enabled = false;
	FeedbackView *feedback_view = nullptr; // Between begin_feedback() and end_feedback().
	LocalVector<FeedbackPass> feedback_readbacks; // On their way from the GPU.
	uint64_t last_feedback_id = 0;
	uint64_t budget = 0;
	VirtualTextures virtual_textures;
	uint32_t tail_size = 128;
	float mip_bias = 0.0f;
	uint32_t max_jobs = 4;
	float unknown_uv_size = 4.0f;
	float fade_time = 0.0f; // In seconds. 0 if mips appear and disappear at once.

	LocalVector<Entry> entries;
	LocalVector<Handle> faded; // Textures whose shown or finest loaded mip changed since the materials were last told.
	LocalVector<uint32_t> free_entries;
	uint64_t frame = 1;
	bool dirty = false;

	Mutex finished_mutex;
	LocalVector<Job *> finished;
	LocalVector<Job *> running;

	uint64_t resident_bytes = 0;
	uint64_t wanted_bytes = 0;
	uint32_t pending = 0;
	uint32_t fading_in = 0;

	Entry *_get(Handle p_handle);
	Handle _get_handle(const Entry &p_entry) const { return (uint64_t(p_entry.generation) << 32) | uint32_t(&p_entry - entries.ptr()); }
	const Entry *_get(Handle p_handle) const { return const_cast<TextureStreaming *>(this)->_get(p_handle); }
	static void _load_job(void *p_job);
	void _apply_finished_jobs();
	bool _evict(Entry &p_entry);
	bool _is_visible(const Entry &p_entry) const;
	static void _feedback_arrived(const Vector<uint8_t> &p_data, uint64_t p_id);
	void _update_wanted();
	void _update_targets();
	void _start_jobs();
	void _update_fades(float p_step);
	uint64_t _get_mip_budget() const { return budget - MIN(budget, virtual_textures.get_memory()); }
	void _start_job(uint32_t p_index);
	void _free_job(Job *p_job);

public:
	// Largest side in pixels of the mips that are always resident, 0 when streaming is off.
	int get_tail_size() const { return enabled ? tail_size : 0; }

	Handle register_texture(RID p_texture, const RenderingServerTypes::TextureStreamingSource &p_source, Image::Format p_gpu_format, int p_resident_mip);
	// Makes it a virtual texture too, if its source can load pages.
	// The formats of the image in the file and in video memory can differ, see VirtualTextures::add_texture().
	void add_virtual_texture(Handle p_handle, Image::Format p_file_format, Image::Format p_image_format, RD::DataFormat p_format, RD::DataFormat p_format_srgb, const RD::TextureView &p_view);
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

	// The same for a view that also draws the feedback pass. Only counts until the feedback has seen the texture.
	_FORCE_INLINE_ void request_estimate(Handle p_handle, float p_pixels_per_uv) {
		Entry *entry = _get(p_handle);
		if (entry) {
			entry->estimated_pixels_per_uv = MAX(entry->estimated_pixels_per_uv, p_pixels_per_uv);
			entry->last_used_frame = frame;
		}
	}

	bool is_feedback_enabled() const { return feedback_enabled; }
	// Whether games run with this project draw the feedback pass. Also true in the editor, so that it can bake their shaders.
	static bool is_feedback_in_project();
	// A view that rarely draws the pass, for example because it isn't updated in every frame, can't rely on it.
	bool is_feedback_recent(const FeedbackView &p_view) const { return feedback_enabled && p_view.finished_frame > 0 && frame <= p_view.finished_frame + 2 * FEEDBACK_PARTS; }

	// Whether the shaders of this project can fade mips. Also true in the editor, like is_feedback_in_project().
	static bool is_fade_in_project();
	// The finest mip that shaders may show, counted from the finest one that is loaded.
	float get_min_lod(Handle p_handle) const {
		const Entry *entry = _get(p_handle);
		return entry ? MAX(entry->shown_mip - entry->resident_mip, 0.0f) : 0.0f;
	}

	int get_virtual_texture_size() const { return enabled ? virtual_textures.get_min_size() : 0; }
	const VirtualTextures &get_virtual_textures() const { return virtual_textures; }
	bool is_virtual(Handle p_handle) const {
		const Entry *entry = _get(p_handle);
		return entry && entry->virtual_texture != VirtualTextures::INVALID_TEXTURE;
	}
	// What a material binds instead of the texture itself, and what its shader has to know then. Only for virtual textures.
	RID get_virtual_texture_pool(Handle p_handle, bool p_srgb) const { return virtual_textures.get_pool_texture(_get(p_handle)->virtual_texture, p_srgb); }
	uint32_t get_virtual_texture_info(Handle p_handle) const { return is_virtual(p_handle) ? virtual_textures.get_shader_info(_get(p_handle)->virtual_texture) : 0; }

	static constexpr int FEEDBACK_DOWNSCALE = 8; // virtual_textures_inc.glsl has it too.
	static constexpr uint32_t FEEDBACK_PARTS = 4;
	static constexpr uint32_t MAX_FEEDBACK_READBACKS = 16;

	// Returns the parts of the pass that this view has to draw in this frame. Usually one, but a view that wasn't updated
	// in every frame catches up. If there are any, the calls below belong to this view until end_feedback().
	FeedbackParts begin_feedback(FeedbackView &r_view);
	uint64_t get_feedback_pass() const { return feedback_view->pass.id; }
	// Returns the number of the material in this pass, whose pixels are ignored if there are too many of them.
	// p_handles has one entry for each slot.
	uint32_t add_feedback_material(const Handle *p_handles);
	// What the draw calls pass to streaming_feedback_inc.glsl, together with the number of the material.
	uint32_t get_feedback_params(int p_anisotropy_level, bool p_transparent) const;
	// After the last part, the image is read back once the GPU is done. p_scale is the size of its pixels in screen pixels.
	void end_feedback(const FeedbackParts &p_parts, RID p_rd_texture, float p_scale);

	// Always keep the full resolution, for uses that can't report what they need (UI, decals, sky, code that reads it back).
	void set_pinned(Handle p_handle, bool p_pinned);
	Ref<Image> load_full_image(Handle p_handle, int p_layer) const;

	// Size in meters assumed for one unit of UV when neither the mesh nor the material tells.
	float get_unknown_uv_size() const { return unknown_uv_size; }

	// p_step is the real time since the last frame in seconds.
	void begin_frame(float p_step);

	void set_budget(uint64_t p_bytes);
	uint64_t get_budget() const { return enabled ? budget : 0; }
	uint64_t get_resident_bytes() const { return resident_bytes + virtual_textures.get_memory(); }
	uint64_t get_wanted_bytes() const { return wanted_bytes + virtual_textures.get_memory(); }
	uint32_t get_pending() const { return pending + fading_in + virtual_textures.get_pending(); }
	Dictionary get_texture_info(Handle p_handle) const;

	TextureStreaming();
	~TextureStreaming();
};

} // namespace RendererRD
