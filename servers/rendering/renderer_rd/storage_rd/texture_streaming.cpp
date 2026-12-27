/**************************************************************************/
/*  texture_streaming.cpp                                                   */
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

#include "texture_streaming.h"

#include "core/config/engine.h"
#include "core/config/project_settings.h"
#include "core/object/callable_mp.h"
#include "core/os/os.h"
#include "core/templates/sort_array.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/shader_compiler.h"

using namespace RendererRD;

// A surface that was visible this recently still counts, so that viewports which don't update every frame
// don't make its textures come and go.
static constexpr uint64_t VISIBLE_FRAMES = 8;
// Each swap makes the materials that use the texture rebuild their uniform sets. Spread them out.
static constexpr uint32_t MAX_SWAPS_PER_FRAME = 16;
static constexpr float IMPORTANCE_HYSTERESIS = 1.4f;
// The feedback sees a different set of pixels each time. A finer mip is loaded as soon as one of them asks for it, a
// coarser one is only used once a whole measuring period went by without.
static constexpr uint64_t MEASURING_PERIOD = 16;

TextureStreaming::Entry *TextureStreaming::_get(Handle p_handle) {
	const uint32_t index = p_handle & 0xFFFFFFFF;
	const uint32_t generation = p_handle >> 32;
	if (generation == 0 || index >= entries.size()) {
		return nullptr;
	}
	Entry &entry = entries[index];
	return entry.used && entry.generation == generation ? &entry : nullptr;
}

TextureStreaming::Handle TextureStreaming::register_texture(RID p_texture, const RenderingServerTypes::TextureStreamingSource &p_source, Image::Format p_gpu_format, int p_resident_mip) {
	ERR_FAIL_COND_V(!enabled, INVALID_HANDLE);
	ERR_FAIL_NULL_V(p_source.load, INVALID_HANDLE);
	ERR_FAIL_COND_V(p_source.layers < 1, INVALID_HANDLE);
	ERR_FAIL_COND_V(p_source.mipmaps < 1 || p_source.mipmaps > (int)TextureStreamingSolver::MAX_MIPS, INVALID_HANDLE);
	ERR_FAIL_INDEX_V(p_resident_mip, p_source.mipmaps, INVALID_HANDLE);

	uint32_t index;
	if (free_entries.is_empty()) {
		index = entries.size();
		entries.push_back(Entry());
	} else {
		index = free_entries[free_entries.size() - 1];
		free_entries.resize(free_entries.size() - 1);
	}

	Entry &entry = entries[index];
	const uint32_t generation = entry.generation;
	entry = Entry();
	entry.generation = generation;
	entry.used = true;
	entry.texture = p_texture;
	entry.source = p_source;
	entry.tail_mip = p_resident_mip;
	entry.resident_mip = p_resident_mip;
	entry.wanted_mip = p_resident_mip;
	entry.target_mip = p_resident_mip;
	entry.shown_mip = p_resident_mip;
	entry.fade_goal = p_resident_mip;
	entry.texels_per_uv = Math::sqrt((float)p_source.width * (float)p_source.height);
	for (int i = 0; i < p_source.mipmaps; i++) {
		const int width = MAX(p_source.width >> i, 1);
		const int height = MAX(p_source.height >> i, 1);
		entry.chain_bytes[i] = Image::get_image_data_size(width, height, p_gpu_format, i < p_source.mipmaps - 1) * p_source.layers;
	}

	resident_bytes += entry.chain_bytes[entry.resident_mip];
	dirty = true;
	return (uint64_t(generation) << 32) | index;
}

void TextureStreaming::add_virtual_texture(Handle p_handle, Image::Format p_file_format, Image::Format p_image_format, RD::DataFormat p_format, RD::DataFormat p_format_srgb, const RD::TextureView &p_view) {
	Entry *entry = _get(p_handle);
	if (entry && entry->virtual_texture == VirtualTextures::INVALID_TEXTURE) {
		entry->virtual_texture = virtual_textures.add_texture(entry->source, p_file_format, p_image_format, p_format, p_format_srgb, p_view);
		dirty = true; // The first one of a format takes a part of the budget.
	}
}

void TextureStreaming::unregister_texture(Handle p_handle) {
	Entry *entry = _get(p_handle);
	if (!entry) {
		return;
	}
	if (entry->virtual_texture != VirtualTextures::INVALID_TEXTURE) {
		virtual_textures.remove_texture(entry->virtual_texture);
		entry->virtual_texture = VirtualTextures::INVALID_TEXTURE;
		// They don't bind the texture itself, so they wouldn't notice.
		if (MaterialStorage::get_singleton()) {
			MaterialStorage::get_singleton()->update_materials_with_virtual_texture(p_handle);
		}
	}
	resident_bytes -= entry->chain_bytes[entry->resident_mip];
	// A running job finds out that its handle is gone when it finishes.
	entry->job = nullptr;
	entry->used = false;
	entry->source = RenderingServerTypes::TextureStreamingSource();
	entry->generation = MAX(entry->generation + 1, 1u);
	free_entries.push_back(p_handle & 0xFFFFFFFF);
	dirty = true;
}

void TextureStreaming::set_texture(Handle p_handle, RID p_texture) {
	Entry *entry = _get(p_handle);
	if (entry) {
		entry->texture = p_texture;
	}
}

void TextureStreaming::set_pinned(Handle p_handle, bool p_pinned) {
	Entry *entry = _get(p_handle);
	if (entry && entry->pinned != p_pinned) {
		entry->pinned = p_pinned;
		dirty = true;
	}
}

Ref<Image> TextureStreaming::load_full_image(Handle p_handle, int p_layer) const {
	const Entry *entry = _get(p_handle);
	ERR_FAIL_NULL_V(entry, Ref<Image>());
	ERR_FAIL_INDEX_V(p_layer, entry->source.layers, Ref<Image>());
	const Vector<Ref<Image>> images = entry->source.load(entry->source.path, p_layer, 1, 0);
	return images.is_empty() ? Ref<Image>() : images[0];
}

void TextureStreaming::set_budget(uint64_t p_bytes) {
	if (budget != p_bytes) {
		budget = p_bytes;
		dirty = true;
	}
}

Dictionary TextureStreaming::get_texture_info(Handle p_handle) const {
	Dictionary info;
	const Entry *entry = _get(p_handle);
	if (!entry) {
		return info;
	}
	info["width"] = entry->source.width;
	info["height"] = entry->source.height;
	info["mipmaps"] = entry->source.mipmaps;
	info["layers"] = entry->source.layers;
	info["tail_mip"] = entry->tail_mip;
	info["resident_mip"] = entry->resident_mip;
	info["wanted_mip"] = entry->pinned ? 0 : entry->wanted_mip;
	info["target_mip"] = entry->target_mip;
	info["shown_mip"] = entry->shown_mip;
	info["pinned"] = entry->pinned;
	info["measured"] = MAX(entry->measured_pixels_per_uv[0], entry->measured_pixels_per_uv[1]) > 0.0f;
	info["resident_bytes"] = entry->chain_bytes[entry->resident_mip];
	info["full_bytes"] = entry->chain_bytes[0];
	virtual_textures.get_texture_info(entry->virtual_texture, info);
	return info;
}

void TextureStreaming::_load_job(void *p_job) {
	Job *job = static_cast<Job *>(p_job);

	const Vector<Ref<Image>> images = job->source.load(job->source.path, 0, job->source.layers, job->mip);
	if (images.size() == job->source.layers) {
		TextureStorage *texture_storage = TextureStorage::get_singleton();
		job->loaded = texture_storage->texture_allocate();
		if (job->source.layered) {
			texture_storage->texture_2d_layered_initialize(job->loaded, images, RSE::TEXTURE_LAYERED_2D_ARRAY);
		} else {
			texture_storage->texture_2d_initialize(job->loaded, images[0]);
		}
	}

	MutexLock lock(job->owner->finished_mutex);
	job->owner->finished.push_back(job);
}

void TextureStreaming::_free_job(Job *p_job) {
	WorkerThreadPool::get_singleton()->wait_for_task_completion(p_job->task);
	running.erase(p_job);
	memdelete(p_job);
}

void TextureStreaming::_apply_finished_jobs() {
	LocalVector<Job *> ready;
	{
		MutexLock lock(finished_mutex);
		uint32_t kept = 0;
		for (Job *job : finished) {
			// A job is in the list a moment before its task ends. Waiting for it here could make this thread run other tasks.
			if (ready.size() < MAX_SWAPS_PER_FRAME && WorkerThreadPool::get_singleton()->is_task_completed(job->task)) {
				ready.push_back(job);
			} else {
				finished[kept++] = job;
			}
		}
		finished.resize(kept);
	}

	TextureStorage *texture_storage = TextureStorage::get_singleton();
	for (Job *job : ready) {
		const TextureStorage::Texture *loaded = texture_storage->get_texture(job->loaded);
		Entry *entry = _get(job->handle);
		if (entry) {
			entry->job = nullptr;
			dirty = true;
			if (loaded) {
				resident_bytes += entry->chain_bytes[job->mip];
				resident_bytes -= entry->chain_bytes[entry->resident_mip];
				entry->resident_mip = job->mip;
				texture_storage->texture_streaming_swap_mips(entry->texture, job->loaded);
			} else {
				// Don't try again every frame. What is already loaded stays in use.
				ERR_PRINT(vformat("Texture streaming: could not load \"%s\". It keeps its current resolution.", job->source.path));
				entry->failed = true;
			}
		} else if (loaded) {
			texture_storage->texture_free(job->loaded);
		}
		_free_job(job);
	}
}

bool TextureStreaming::_evict(Entry &p_entry) {
	if (!TextureStorage::get_singleton()->texture_streaming_drop_mips(p_entry.texture, p_entry.target_mip - p_entry.resident_mip)) {
		return false;
	}
	resident_bytes -= p_entry.chain_bytes[p_entry.resident_mip];
	resident_bytes += p_entry.chain_bytes[p_entry.target_mip];
	p_entry.resident_mip = p_entry.target_mip;
	faded.push_back(_get_handle(p_entry)); // What shaders may show is counted from it.
	return true;
}

bool TextureStreaming::_is_visible(const Entry &p_entry) const {
	return p_entry.last_used_frame > 0 && p_entry.last_used_frame + VISIBLE_FRAMES >= frame;
}

TextureStreaming::FeedbackParts TextureStreaming::begin_feedback(FeedbackView &r_view) {
	FeedbackParts parts;
	if (!feedback_enabled) {
		return parts;
	}
	const uint64_t elapsed = frame - r_view.last_part_frame;
	if (elapsed == 0) {
		return parts; // Drawn more than once in this frame.
	}
	if (elapsed > FEEDBACK_PARTS) {
		r_view.next_part = 0; // What the first parts saw is too old.
	}
	if (r_view.next_part == 0) {
		if (feedback_readbacks.size() >= MAX_FEEDBACK_READBACKS) {
			return parts;
		}
		r_view.pass = FeedbackPass();
		r_view.pass.id = ++last_feedback_id;
		r_view.pass_number++;
	}
	parts.first = r_view.next_part;
	parts.turn = r_view.pass_number + r_view.pass_number / 16; // Not in step with the point that the pass looks at, which comes round after 16.
	parts.count = MIN(elapsed, uint64_t(FEEDBACK_PARTS - r_view.next_part));
	r_view.last_part_frame = frame;
	feedback_view = &r_view;
	return parts;
}

static_assert(TextureStreamingFeedback::SLOT_COUNT == ShaderCompiler::MAX_STREAMING_SLOTS);

uint32_t TextureStreaming::add_feedback_material(const Handle *p_handles) {
	FeedbackPass &feedback_pass = feedback_view->pass;
	if (feedback_pass.material_count >= TextureStreamingFeedback::MAX_MATERIALS) {
		return TextureStreamingFeedback::IGNORED_MATERIAL;
	}
	for (uint32_t i = 0; i < TextureStreamingFeedback::SLOT_COUNT; i++) {
		feedback_pass.handles.push_back(p_handles[i]);
	}
	return feedback_pass.material_count++;
}

uint32_t TextureStreaming::get_feedback_params(int p_anisotropy_level, bool p_transparent) const {
	return uint32_t(feedback_view->pass.id & 0xFF) << 16 | uint32_t(CLAMP(p_anisotropy_level, 0, 7)) << 24 | uint32_t(p_transparent) << 31;
}

void TextureStreaming::end_feedback(const FeedbackParts &p_parts, RID p_rd_texture, float p_scale) {
	FeedbackView &view = *feedback_view;
	feedback_view = nullptr;
	view.next_part = (p_parts.first + p_parts.count) % FEEDBACK_PARTS;
	if (view.next_part != 0) {
		return;
	}
	view.finished_frame = frame;

	FeedbackPass &feedback_pass = view.pass;
	if (feedback_pass.material_count == 0) {
		return;
	}
	feedback_pass.scale = p_scale;
	const uint64_t id = feedback_pass.id;
	feedback_readbacks.push_back(feedback_pass);
	if (RD::get_singleton()->texture_get_data_async(p_rd_texture, 0, callable_mp_static(&TextureStreaming::_feedback_arrived).bind(id)) != OK) {
		// Making room for the data can run the callbacks of earlier passes, so it may not be the last one anymore.
		for (uint32_t i = 0; i < feedback_readbacks.size(); i++) {
			if (feedback_readbacks[i].id == id) {
				feedback_readbacks.remove_at_unordered(i);
				break;
			}
		}
	}
}

void TextureStreaming::_feedback_arrived(const Vector<uint8_t> &p_data, uint64_t p_id) {
	TextureStorage *texture_storage = TextureStorage::get_singleton();
	TextureStreaming *self = texture_storage ? texture_storage->get_texture_streaming() : nullptr;
	if (!self) {
		return; // Shutting down.
	}
	for (uint32_t i = 0; i < self->feedback_readbacks.size(); i++) {
		const FeedbackPass &readback = self->feedback_readbacks[i];
		if (readback.id != p_id) {
			continue;
		}
		LocalVector<float> pixels_per_uv;
		const uint32_t pixel_count = p_data.size() / sizeof(TextureStreamingFeedback::Pixel);
		const TextureStreamingFeedback::Pixel *pixels = reinterpret_cast<const TextureStreamingFeedback::Pixel *>(p_data.ptr());
		LocalVector<TextureStreamingFeedback::Pixel> mip_pixels; // Those that aren't about pages.
		if (self->virtual_textures.get_memory() > 0) {
			for (uint32_t j = 0; j < pixel_count; j++) {
				uint32_t page;
				memcpy(&page, &pixels[j].uv_per_pixel, sizeof(page));
				if ((page & VirtualTextures::PAGE_FLAG) == 0) {
					mip_pixels.push_back(pixels[j]);
				} else if (pixels[j].id < readback.handles.size()) {
					const Entry *entry = self->_get(readback.handles[pixels[j].id]);
					if (entry && entry->virtual_texture != VirtualTextures::INVALID_TEXTURE) {
						self->virtual_textures.touch(entry->virtual_texture, page, self->frame);
					}
				}
			}
			pixels = mip_pixels.ptr();
		}
		TextureStreamingFeedback::reduce(pixels, pixels == mip_pixels.ptr() ? mip_pixels.size() : pixel_count, readback.material_count, readback.scale, pixels_per_uv);
		for (uint32_t j = 0; j < pixels_per_uv.size(); j++) {
			Entry *entry = pixels_per_uv[j] > 0.0f ? self->_get(readback.handles[j]) : nullptr;
			if (entry) {
				entry->measured_pixels_per_uv[0] = MAX(entry->measured_pixels_per_uv[0], pixels_per_uv[j]);
			}
		}
		self->feedback_readbacks.remove_at_unordered(i);
		return;
	}
}

void TextureStreaming::_update_wanted() {
	for (Entry &entry : entries) {
		if (!entry.used) {
			continue;
		}
		const float measured = MAX(entry.measured_pixels_per_uv[0], entry.measured_pixels_per_uv[1]);
		if (frame % MEASURING_PERIOD == 0) {
			entry.measured_pixels_per_uv[1] = entry.measured_pixels_per_uv[0];
			entry.measured_pixels_per_uv[0] = 0.0f;
		}

		bool confirmed = true;
		if (entry.estimated_pixels_per_uv > 0.0f) {
			if (measured > 0.0f) {
				entry.estimated_since = 0;
				entry.pixels_per_uv = MAX(entry.pixels_per_uv, measured);
			} else {
				if (entry.estimated_since == 0) {
					entry.estimated_since = frame;
				}
				// Not seen by the feedback: hidden, tiny, or not drawn yet. Load it if there is room.
				confirmed = entry.pixels_per_uv > 0.0f || frame < entry.estimated_since + MEASURING_PERIOD;
				entry.pixels_per_uv = MAX(entry.pixels_per_uv, entry.estimated_pixels_per_uv);
			}
			entry.estimated_pixels_per_uv = 0.0f;
		} else if (!_is_visible(entry)) {
			entry.estimated_since = 0;
		}
		if (entry.pixels_per_uv <= 0.0f) {
			continue;
		}
		if (confirmed != entry.confirmed) {
			entry.confirmed = confirmed;
			dirty = true;
		}
		const float lod = TextureStreamingSolver::compute_lod(entry.texels_per_uv, entry.pixels_per_uv) + mip_bias;
		const uint8_t mip = TextureStreamingSolver::lod_to_mip(lod, entry.wanted_mip, entry.tail_mip);
		if (mip != entry.wanted_mip) {
			entry.wanted_mip = mip;
			dirty = true;
		}
		// Under pressure, a different importance changes which textures lose a mip. Ignore small camera moves.
		if (entry.pixels_per_uv > entry.importance * IMPORTANCE_HYSTERESIS || entry.pixels_per_uv < entry.importance / IMPORTANCE_HYSTERESIS) {
			entry.importance = entry.pixels_per_uv;
			dirty = true;
		}
		entry.pixels_per_uv = 0.0f;
	}
}

void TextureStreaming::_update_targets() {
	LocalVector<TextureStreamingSolver::Item> items;
	LocalVector<uint32_t> indices;
	items.reserve(entries.size());
	indices.reserve(entries.size());
	for (uint32_t i = 0; i < entries.size(); i++) {
		const Entry &entry = entries[i];
		if (!entry.used) {
			continue;
		}
		TextureStreamingSolver::Item item;
		memcpy(item.chain_bytes, entry.chain_bytes, sizeof(item.chain_bytes));
		item.tail_mip = entry.failed ? entry.resident_mip : entry.tail_mip;
		item.resident_mip = entry.resident_mip;
		item.wanted_mip = entry.failed ? entry.resident_mip : entry.wanted_mip;
		item.visible = _is_visible(entry);
		item.confirmed = entry.confirmed;
		item.pinned = entry.pinned && !entry.failed;
		item.importance = entry.importance;
		item.last_used_frame = entry.last_used_frame;
		items.push_back(item);
		indices.push_back(i);
	}

	const TextureStreamingSolver::Result result = TextureStreamingSolver::solve(items, _get_mip_budget());
	wanted_bytes = result.wanted_bytes;
	if (result.required_bytes > _get_mip_budget()) {
		WARN_PRINT_ONCE(vformat("Texture streaming: the budget of %d MiB is too small. %d MiB are always in use, by textures that must keep their full resolution, by the smallest mipmaps of the others and by the pools of virtual textures. Raise \"rendering/textures/streaming/budget_mb\", or lower \"rendering/textures/streaming/always_resident_size\".", budget / (1024 * 1024), Math::division_round_up(result.required_bytes + virtual_textures.get_memory(), uint64_t(1024 * 1024))));
	}
	for (uint32_t i = 0; i < items.size(); i++) {
		entries[indices[i]].target_mip = items[i].target_mip;
	}
}

void TextureStreaming::_start_job(uint32_t p_index) {
	Entry &entry = entries[p_index];
	Job *job = memnew(Job);
	job->owner = this;
	job->handle = (uint64_t(entry.generation) << 32) | p_index;
	job->source = entry.source;
	job->mip = entry.target_mip;
	entry.job = job;
	running.push_back(job);
	job->task = WorkerThreadPool::get_singleton()->add_native_task(&TextureStreaming::_load_job, job, false, "TextureStreaming");
}

void TextureStreaming::_start_jobs() {
	struct Candidate {
		uint32_t index = 0;
		int missing_mips = 0; // Negative when the texture has more than it should.
		float importance = 0.0f;
		bool operator<(const Candidate &p_other) const {
			// Evictions first, as they make room. Then the blurriest textures, then the largest on screen.
			const bool evicts = missing_mips < 0;
			if (evicts != (p_other.missing_mips < 0)) {
				return evicts;
			}
			if (missing_mips != p_other.missing_mips) {
				return evicts ? missing_mips < p_other.missing_mips : missing_mips > p_other.missing_mips;
			}
			if (importance != p_other.importance) {
				return evicts ? importance < p_other.importance : importance > p_other.importance;
			}
			return index < p_other.index;
		}
	};

	LocalVector<Candidate> candidates;
	uint64_t committed = 0; // What will be resident once the running jobs are done, counting evictions as not done yet.
	pending = 0;
	for (uint32_t i = 0; i < entries.size(); i++) {
		Entry &entry = entries[i];
		if (!entry.used) {
			continue;
		}
		// Mips that are already hidden stay so until they are gone.
		entry.fading_out = entry.job && entry.job->mip > entry.resident_mip && entry.fading_out;
		uint64_t bytes = entry.chain_bytes[entry.resident_mip];
		if (entry.job) {
			bytes = MAX(bytes, entry.chain_bytes[entry.job->mip]);
			pending++;
		} else if (entry.target_mip != entry.resident_mip) {
			candidates.push_back({ i, (int)entry.resident_mip - (int)entry.target_mip, entry.importance });
			pending++;
		}
		committed += bytes;
	}
	candidates.sort();

	uint32_t evictions = 0;
	for (const Candidate &candidate : candidates) {
		Entry &entry = entries[candidate.index];
		if (candidate.missing_mips < 0) {
			// Only a tight budget takes away mips that can be seen. Hide them first.
			if (fade_time > 0.0f && _is_visible(entry) && entry.wanted_mip < entry.target_mip && entry.shown_mip < entry.target_mip) {
				entry.fading_out = true;
				continue;
			}
			if (evictions == MAX_SWAPS_PER_FRAME) {
				entry.fading_out = true;
				dirty = true; // Go on in the next frame.
				continue;
			}
			evictions++;
			if (_evict(entry)) {
				// The GPU may use the old texture until the end of this frame, so loads get the room in the next one.
				dirty = true;
				pending--;
				continue;
			}
			// Read the smaller mips from the file instead.
			entry.fading_out = true;
		} else {
			const uint64_t extra = entry.chain_bytes[entry.target_mip] - entry.chain_bytes[entry.resident_mip];
			if (!entry.pinned && committed + extra > _get_mip_budget()) {
				continue; // Wait for the evictions.
			}
			committed += extra;
		}
		if (running.size() < max_jobs) {
			_start_job(candidate.index);
		}
	}
}

void TextureStreaming::_update_fades(float p_step) {
	fading_in = 0;
	for (Entry &entry : entries) {
		if (!entry.used) {
			continue;
		}
		entry.shown_mip = MAX(entry.shown_mip, (float)entry.resident_mip);
		const uint8_t goal = entry.fading_out ? MAX(entry.target_mip, entry.resident_mip) : entry.resident_mip;
		if (goal != entry.fade_goal) {
			entry.fade_goal = goal;
			// Several mips at once take as long as a single one, or the first look at a texture would stay blurry for long.
			entry.fade_speed = MAX(Math::abs(goal - entry.shown_mip), 1.0f) / MAX(fade_time, 0.001f);
		}
		if (entry.shown_mip == goal) {
			continue;
		}

		faded.push_back(_get_handle(entry));
		if (fade_time <= 0.0f || !_is_visible(entry)) {
			entry.shown_mip = goal;
		} else {
			entry.shown_mip = Math::move_toward(entry.shown_mip, (float)goal, entry.fade_speed * p_step);
		}
		if (entry.shown_mip != goal) {
			fading_in += entry.fading_out ? 0 : 1;
		} else if (entry.fading_out) {
			dirty = true; // Nobody sees the mips anymore, so they can go.
		}
	}
	if (!faded.is_empty() && fade_time > 0.0f) {
		MaterialStorage::get_singleton()->update_streaming_min_lods(faded.span());
	}
	faded.clear();
}

void TextureStreaming::begin_frame(float p_step) {
	if (!enabled) {
		return;
	}

	virtual_textures.begin_frame(frame, fade_time > 0.0f ? p_step / fade_time : 1.0f);
	_apply_finished_jobs();
	_update_fades(p_step);
	_update_wanted();

	// Textures that went out of view don't report anything, so look again from time to time.
	if (dirty || frame % VISIBLE_FRAMES == 0) {
		dirty = false;
		_update_targets();
		_start_jobs();
	}
	frame++;
}

bool TextureStreaming::is_feedback_in_project() {
	return GLOBAL_GET("rendering/textures/streaming/enabled") && GLOBAL_GET("rendering/textures/streaming/gpu_feedback");
}

bool TextureStreaming::is_fade_in_project() {
	return GLOBAL_GET("rendering/textures/streaming/enabled") && (float)GLOBAL_GET("rendering/textures/streaming/fade_time") > 0.0f;
}

TextureStreaming::TextureStreaming() {
	// The editor shows and saves textures in many ways that expect all of the data.
	enabled = GLOBAL_GET("rendering/textures/streaming/enabled") && !Engine::get_singleton()->is_editor_hint();
	feedback_enabled = enabled && is_feedback_in_project();
	tail_size = MAX(1, (int)GLOBAL_GET("rendering/textures/streaming/always_resident_size"));
	mip_bias = GLOBAL_GET("rendering/textures/streaming/mipmap_bias");
	if (enabled && is_fade_in_project() && OS::get_singleton()->get_current_rendering_method() == "forward_plus") {
		fade_time = GLOBAL_GET("rendering/textures/streaming/fade_time");
	}
	max_jobs = MAX(1, (int)GLOBAL_GET("rendering/textures/streaming/max_concurrent_loads"));
	if (feedback_enabled && VirtualTextures::is_enabled_in_project() && OS::get_singleton()->get_current_rendering_method() == "forward_plus") {
		virtual_textures.enable();
	}
	unknown_uv_size = GLOBAL_GET("rendering/textures/streaming/custom_shader_uv_size");
	set_budget(uint64_t(MAX(0, (int)GLOBAL_GET("rendering/textures/streaming/budget_mb"))) * 1024 * 1024);
}

TextureStreaming::~TextureStreaming() {
	for (Job *job : running) {
		WorkerThreadPool::get_singleton()->wait_for_task_completion(job->task);
		if (job->loaded.is_valid()) {
			TextureStorage::get_singleton()->texture_free(job->loaded);
		}
		memdelete(job);
	}
}
