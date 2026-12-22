/**************************************************************************/
/*  ray_tracing_surface_cache.cpp                                          */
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

#include "ray_tracing_surface_cache.h"

#include "core/math/projection.h"
#include "core/math/transform_3d.h"
#include "core/templates/hashfuncs.h"
#include "servers/rendering/renderer_geometry_instance.h"

using namespace RendererRD;

/* PACKER */

void RayTracingSurfaceCache::Packer::reset(int p_size) {
	shelves.clear();
	size = p_size;
	next_y = 0;
}

bool RayTracingSurfaceCache::Packer::allocate(int p_w, int p_h, Rect &r_rect) {
	const int w = p_w + 2;
	const int h = p_h + 2;
	if (w > size || h > size) {
		return false;
	}

	// Best shelf: tall enough, wastes the least height, has room left.
	int best = -1;
	for (uint32_t i = 0; i < shelves.size(); i++) {
		const Shelf &s = shelves[i];
		if (s.height < h || s.x + w > size || s.height > h * 2) {
			continue;
		}
		if (best < 0 || s.height < shelves[best].height) {
			best = i;
		}
	}
	if (best < 0) {
		if (next_y + h > size) {
			return false;
		}
		Shelf s;
		s.y = next_y;
		s.height = h;
		shelves.push_back(s);
		next_y += h;
		best = shelves.size() - 1;
	}

	Shelf &s = shelves[best];
	r_rect.x = s.x + 1;
	r_rect.y = s.y + 1;
	r_rect.w = p_w;
	r_rect.h = p_h;
	s.x += w;
	return true;
}

/* CARDS */

void RayTracingSurfaceCache::card_sizes(const Vector3 &p_size, Size2i r_sizes[CARD_COUNT]) {
	const float longest = MAX(p_size.x, MAX(p_size.y, p_size.z));
	const float texel = MAX(longest / float(MAX_CARD), 1.0f / TEXELS_PER_UNIT);
	for (int card = 0; card < CARD_COUNT; card++) {
		const int a = card_axis(card);
		const float u = p_size[(a + 1) % 3];
		const float v = p_size[(a + 2) % 3];
		r_sizes[card].x = CLAMP(int(Math::ceil(u / texel)), MIN_CARD, MAX_CARD);
		r_sizes[card].y = CLAMP(int(Math::ceil(v / texel)), MIN_CARD, MAX_CARD);
	}
}

uint32_t RayTracingSurfaceCache::Key::hash() const {
	uint32_t h = hash_murmur3_one_64(mesh.get_id());
	h = hash_murmur3_one_64(material_override.get_id(), h);
	for (const RID &m : surface_materials) {
		h = hash_murmur3_one_64(m.get_id(), h);
	}
	return hash_fmix32(h);
}

void RayTracingSurfaceCache::init(Capturer *p_capturer) {
	ERR_FAIL_COND(initialized);
	capturer = p_capturer;
	RenderingDevice *rd = RD::get_singleton();

	RD::TextureFormat tf;
	tf.width = ATLAS_SIZE;
	tf.height = ATLAS_SIZE;
	tf.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
	tf.format = RD::DATA_FORMAT_R8G8B8A8_UNORM;
	albedo_atlas = rd->texture_create(tf, RD::TextureView());
	rd->set_resource_name(albedo_atlas, "Ray Tracing Card Albedo");
	tf.format = RD::DATA_FORMAT_R16G16B16A16_SFLOAT;
	emission_atlas = rd->texture_create(tf, RD::TextureView());
	rd->set_resource_name(emission_atlas, "Ray Tracing Card Emission");
	tf.format = RD::DATA_FORMAT_R32_SFLOAT;
	depth_atlas = rd->texture_create(tf, RD::TextureView());
	rd->set_resource_name(depth_atlas, "Ray Tracing Card Depth");

	// Same attachments as the material pass of bake_render_uv2: albedo, normal, ORM, emission, depth, depth buffer.
	RD::TextureFormat sf;
	sf.width = MAX_CARD * 4;
	sf.height = MAX_CARD * 2;
	sf.usage_bits = RD::TEXTURE_USAGE_COLOR_ATTACHMENT_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
	const RD::DataFormat formats[5] = { RD::DATA_FORMAT_R8G8B8A8_UNORM, RD::DATA_FORMAT_R8G8B8A8_UNORM, RD::DATA_FORMAT_R8G8B8A8_UNORM, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, RD::DATA_FORMAT_R32_SFLOAT };
	Vector<RID> attachments;
	for (int i = 0; i < 5; i++) {
		sf.format = formats[i];
		scratch_textures[i] = rd->texture_create(sf, RD::TextureView());
		attachments.push_back(scratch_textures[i]);
	}
	sf.usage_bits = RD::TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
	sf.format = rd->texture_is_format_supported_for_usage(RD::DATA_FORMAT_D32_SFLOAT, RD::TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) ? RD::DATA_FORMAT_D32_SFLOAT : RD::DATA_FORMAT_X8_D24_UNORM_PACK32;
	scratch_textures[5] = rd->texture_create(sf, RD::TextureView());
	attachments.push_back(scratch_textures[5]);
	scratch_framebuffer = rd->framebuffer_create(attachments);

	card_buffer_capacity = 256;
	card_buffer = rd->storage_buffer_create(card_buffer_capacity * sizeof(CardSetGPU));

	initialized = true;
	clear();
}

void RayTracingSurfaceCache::free() {
	if (!initialized) {
		return;
	}
	RenderingDevice *rd = RD::get_singleton();
	if (scratch_framebuffer.is_valid() && rd->framebuffer_is_valid(scratch_framebuffer)) {
		rd->free_rid(scratch_framebuffer);
	}
	scratch_framebuffer = RID();
	for (RID &t : scratch_textures) {
		if (t.is_valid()) {
			rd->free_rid(t);
			t = RID();
		}
	}
	for (RID *t : { &albedo_atlas, &emission_atlas, &depth_atlas, &card_buffer }) {
		if (t->is_valid()) {
			rd->free_rid(*t);
			*t = RID();
		}
	}
	lookup.clear();
	card_sets.clear();
	card_sets_gpu.clear();
	pending.clear();
	initialized = false;
}

void RayTracingSurfaceCache::clear() {
	lookup.clear();
	card_sets.clear();
	card_sets_gpu.clear();
	pending.clear();
	atlas_full_count = 0;
	packer.reset(ATLAS_SIZE);
	gpu_dirty = true;
	if (initialized) {
		RenderingDevice *rd = RD::get_singleton();
		rd->texture_clear(albedo_atlas, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(emission_atlas, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(depth_atlas, Color(0, 0, 0, 0), 0, 1, 0, 1);
	}
}

uint32_t RayTracingSurfaceCache::get_card_set(RID p_mesh, const AABB &p_aabb, RID p_material_override, const Vector<RID> &p_surface_materials) {
	ERR_FAIL_COND_V(!initialized, INVALID);

	Key key;
	key.mesh = p_mesh;
	key.material_override = p_material_override;
	key.surface_materials = p_surface_materials;
	HashMap<Key, uint32_t, KeyHasher>::Iterator E = lookup.find(key);
	if (E) {
		return E->value;
	}

	const float longest = p_aabb.get_longest_axis_size();
	if (!(longest > 0.0f) || !Math::is_finite(longest)) {
		return INVALID;
	}

	// Flat meshes get a thin box, so every card has a valid projection.
	AABB box = p_aabb;
	const float min_extent = MAX(longest * 0.01f, 0.001f);
	for (int i = 0; i < 3; i++) {
		if (box.size[i] < min_extent) {
			box.position[i] -= (min_extent - box.size[i]) * 0.5f;
			box.size[i] = min_extent;
		}
	}

	CardSet set;
	set.key = key;
	set.aabb = box;

	Size2i sizes[CARD_COUNT];
	card_sizes(box.size, sizes);
	set.allocated = true;
	for (int card = 0; card < CARD_COUNT; card++) {
		if (!packer.allocate(sizes[card].x, sizes[card].y, set.rects[card])) {
			set.allocated = false;
			break;
		}
	}
	if (!set.allocated) {
		atlas_full_count++;
	}

	const uint32_t id = card_sets.size();
	card_sets.push_back(set);

	CardSetGPU gpu;
	for (int i = 0; i < 3; i++) {
		gpu.aabb_min[i] = box.position[i];
		gpu.aabb_size[i] = box.size[i];
	}
	gpu.margin = box.get_longest_axis_size() * 0.05f;
	gpu.ready = 0;
	for (int card = 0; card < CARD_COUNT; card++) {
		const Rect &r = set.rects[card];
		gpu.rects[card][0] = uint32_t(r.x) | (uint32_t(r.y) << 16);
		gpu.rects[card][1] = uint32_t(r.w) | (uint32_t(r.h) << 16);
	}
	card_sets_gpu.push_back(gpu);
	gpu_dirty = true;

	lookup.insert(key, id);
	if (set.allocated) {
		pending.push_back(id);
	}
	return id;
}

void RayTracingSurfaceCache::_capture(uint32_t p_set) {
	CardSet &set = card_sets[p_set];
	CardSetGPU &gpu = card_sets_gpu[p_set];
	RenderGeometryInstance *instance = capturer->card_instance_create(set.key.mesh, set.key.material_override, set.key.surface_materials);
	if (!instance) {
		return;
	}

	RenderingDevice *rd = RD::get_singleton();
	const Vector3 center = set.aabb.get_center();
	const Vector3 half = set.aabb.size * 0.5f;
	const float margin = gpu.margin;

	for (int card = 0; card < CARD_COUNT; card++) {
		const int a = card_axis(card);
		const int ua = (a + 1) % 3;
		const int va = (a + 2) % 3;
		const bool positive = card_positive(card);

		Vector3 x_axis;
		x_axis[ua] = positive ? 1.0f : -1.0f;
		Vector3 y_axis;
		y_axis[va] = 1.0f;
		Vector3 z_axis;
		z_axis[a] = positive ? 1.0f : -1.0f;

		Transform3D cam;
		cam.basis.set_columns(x_axis, y_axis, z_axis);
		cam.origin = center + z_axis * (half[a] + margin);

		Projection projection;
		projection.set_orthogonal(-half[ua], half[ua], -half[va], half[va], margin * 0.5f, half[a] * 2.0f + margin * 2.0f);

		const Rect &r = set.rects[card];
		const Vector2i scratch_pos((card % 4) * MAX_CARD, (card / 4) * MAX_CARD);
		capturer->card_render(instance, cam, projection, scratch_framebuffer, Rect2i(scratch_pos, Size2i(r.w, r.h)));

		const Vector3 from(scratch_pos.x, scratch_pos.y, 0);
		const Vector3 to(r.x, r.y, 0);
		const Vector3 size(r.w, r.h, 1);
		rd->texture_copy(scratch_textures[0], albedo_atlas, from, to, size, 0, 0, 0, 0);
		rd->texture_copy(scratch_textures[3], emission_atlas, from, to, size, 0, 0, 0, 0);
		rd->texture_copy(scratch_textures[4], depth_atlas, from, to, size, 0, 0, 0, 0);
	}

	capturer->card_instance_free(instance);
	set.captured = true;
	gpu.ready = 1;
	gpu_dirty = true;
}

void RayTracingSurfaceCache::update() {
	if (!initialized) {
		return;
	}

	if (!pending.is_empty()) {
		RD::get_singleton()->draw_command_begin_label("Ray Tracing Card Capture");
		const uint32_t count = MIN(pending.size(), uint32_t(CAPTURES_PER_FRAME));
		for (uint32_t i = 0; i < count; i++) {
			_capture(pending[i]);
		}
		// Keep the queue in order (first seen, first captured).
		for (uint32_t i = count; i < pending.size(); i++) {
			pending[i - count] = pending[i];
		}
		pending.resize(pending.size() - count);
		RD::get_singleton()->draw_command_end_label();
	}

	if (!gpu_dirty || card_sets_gpu.is_empty()) {
		return;
	}
	RenderingDevice *rd = RD::get_singleton();
	if (card_buffer_capacity < card_sets_gpu.size()) {
		rd->free_rid(card_buffer);
		card_buffer_capacity = Math::next_power_of_2(card_sets_gpu.size());
		card_buffer = rd->storage_buffer_create(card_buffer_capacity * sizeof(CardSetGPU));
	}
	rd->buffer_update(card_buffer, 0, card_sets_gpu.size() * sizeof(CardSetGPU), card_sets_gpu.ptr());
	gpu_dirty = false;
}

RayTracingSurfaceCache::Stats RayTracingSurfaceCache::get_stats() const {
	Stats stats;
	stats.card_sets = card_sets.size();
	stats.pending = pending.size();
	stats.atlas_full = atlas_full_count;
	stats.atlas_used = float(packer.get_used_height()) / float(ATLAS_SIZE);
	return stats;
}
