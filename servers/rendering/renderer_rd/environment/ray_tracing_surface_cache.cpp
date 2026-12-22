/**************************************************************************/
/*  ray_tracing_surface_cache.cpp                                         */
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
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/rendering_server.h"
#include "servers/rendering/rendering_server_globals.h"

using namespace RendererRD;

/* PACKER */

void RayTracingSurfaceCache::Packer::reset(int p_size) {
	shelves.clear();
	size = p_size;
	next_y = 0;
}

bool RayTracingSurfaceCache::Packer::_place(Shelf &p_shelf, int p_w, int p_h, Rect &r_rect) {
	for (uint32_t i = 0; i < p_shelf.free_spans.size(); i++) {
		Span &span = p_shelf.free_spans[i];
		if (span.w < p_w + 2) {
			continue;
		}
		r_rect.x = span.x + 1;
		r_rect.y = p_shelf.y + 1;
		r_rect.w = p_w;
		r_rect.h = p_h;
		span.x += p_w + 2;
		span.w -= p_w + 2;
		if (span.w == 0) {
			p_shelf.free_spans.remove_at(i);
		}
		return true;
	}
	return false;
}

bool RayTracingSurfaceCache::Packer::allocate(int p_w, int p_h, Rect &r_rect) {
	const int w = p_w + 2;
	const int h = p_h + 2;
	if (w > size || h > size) {
		return false;
	}

	// Best shelf in use: tall enough, wastes the least height, has room left.
	int best = -1;
	int best_empty = -1;
	for (uint32_t i = 0; i < shelves.size(); i++) {
		const Shelf &s = shelves[i];
		if (s.height < h) {
			continue;
		}
		if (_is_empty(s)) {
			if (best_empty < 0 || s.height < shelves[best_empty].height) {
				best_empty = i;
			}
			continue;
		}
		if (s.height > h * 2 || (best >= 0 && s.height >= shelves[best].height)) {
			continue;
		}
		for (const Span &span : s.free_spans) {
			if (span.w >= w) {
				best = i;
				break;
			}
		}
	}

	if (best < 0 && best_empty >= 0) {
		// An emptied shelf: take the height that is needed and leave the rest as another empty shelf.
		best = best_empty;
		if (shelves[best].height > h) {
			Shelf rest;
			rest.y = shelves[best].y + h;
			rest.height = shelves[best].height - h;
			rest.free_spans.push_back({ 0, size });
			shelves[best].height = h;
			shelves.insert(best + 1, rest);
		}
	}
	if (best < 0) {
		if (next_y + h > size) {
			return false;
		}
		Shelf s;
		s.y = next_y;
		s.height = h;
		s.free_spans.push_back({ 0, size });
		shelves.push_back(s);
		next_y += h;
		best = shelves.size() - 1;
	}
	return _place(shelves[best], p_w, p_h, r_rect);
}

void RayTracingSurfaceCache::Packer::release(const Rect &p_rect) {
	uint32_t index = 0;
	while (index < shelves.size() && shelves[index].y != p_rect.y - 1) {
		index++;
	}
	ERR_FAIL_COND(index == shelves.size());

	// Give the span back, joined with free neighbours.
	LocalVector<Span> &spans = shelves[index].free_spans;
	const Span span = { p_rect.x - 1, p_rect.w + 2 };
	uint32_t at = 0;
	while (at < spans.size() && spans[at].x < span.x) {
		at++;
	}
	spans.insert(at, span);
	if (at + 1 < spans.size() && spans[at].x + spans[at].w == spans[at + 1].x) {
		spans[at].w += spans[at + 1].w;
		spans.remove_at(at + 1);
	}
	if (at > 0 && spans[at - 1].x + spans[at - 1].w == spans[at].x) {
		spans[at - 1].w += spans[at].w;
		spans.remove_at(at);
	}
	if (!_is_empty(shelves[index])) {
		return;
	}

	// Join empty shelves, so their height can be used for anything again.
	if (index + 1 < shelves.size() && _is_empty(shelves[index + 1])) {
		shelves[index].height += shelves[index + 1].height;
		shelves.remove_at(index + 1);
	}
	if (index > 0 && _is_empty(shelves[index - 1])) {
		shelves[index - 1].height += shelves[index].height;
		shelves.remove_at(index);
		index--;
	}
	if (index == shelves.size() - 1) {
		next_y = shelves[index].y;
		shelves.remove_at(index);
	}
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

	_grow_mask_array(MIN_MASKS);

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
	for (RID *t : { &albedo_atlas, &emission_atlas, &depth_atlas, &card_buffer, &mask_array }) {
		if (t->is_valid()) {
			rd->free_rid(*t);
			*t = RID();
		}
	}
	if (mask_quad.is_valid()) {
		MeshStorage::get_singleton()->mesh_free(mask_quad);
		mask_quad = RID();
	}
	mask_capacity = 0;
	lookup.clear();
	card_sets.clear();
	card_sets_gpu.clear();
	pending.clear();
	recaptures.clear();
	mask_lookup.clear();
	masks.clear();
	pending_masks.clear();
	mask_recaptures.clear();
	initialized = false;
}

void RayTracingSurfaceCache::clear() {
	lookup.clear();
	card_sets.clear();
	card_sets_gpu.clear();
	free_card_sets.clear();
	pending.clear();
	recaptures.clear();
	mask_lookup.clear();
	masks.clear();
	pending_masks.clear();
	mask_recaptures.clear();
	atlas_full_count = 0;
	last_eviction = 0;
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
	const uint64_t frame = RSG::rasterizer->get_frame_number();
	if (E) {
		CardSet &set = card_sets[E->value];
		// Once per frame, however many instances share it.
		if (set.last_used != frame && card_sets_gpu[E->value].ready && !set.recapture_queued && _hash_materials(key) != set.materials_hash && set.throttle.is_due(frame)) {
			set.recapture_queued = true;
			recaptures.push_back(E->value);
		}
		set.last_used = frame;
		if (!set.allocated && frame - set.last_attempt >= KEEP_FRAMES) {
			atlas_full_count--;
			_place_card_set(E->value, frame);
		}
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

	set.in_use = true;
	set.last_used = frame;

	CardSetGPU gpu;
	for (int i = 0; i < 3; i++) {
		gpu.aabb_min[i] = box.position[i];
		gpu.aabb_size[i] = box.size[i];
	}
	gpu.margin = box.get_longest_axis_size() * 0.05f;

	uint32_t id;
	if (free_card_sets.is_empty()) {
		id = card_sets.size();
		card_sets.push_back(set);
		card_sets_gpu.push_back(gpu);
	} else {
		id = free_card_sets[free_card_sets.size() - 1];
		free_card_sets.resize(free_card_sets.size() - 1);
		card_sets[id] = set;
		card_sets_gpu[id] = gpu;
	}
	lookup.insert(key, id);
	gpu_dirty = true;
	_place_card_set(id, frame);
	return id;
}

// Finds room for all six cards, or for none.
bool RayTracingSurfaceCache::_allocate_rects(uint32_t p_set) {
	CardSet &set = card_sets[p_set];
	Size2i sizes[CARD_COUNT];
	card_sizes(set.aabb.size, sizes);
	for (int card = 0; card < CARD_COUNT; card++) {
		if (!packer.allocate(sizes[card].x, sizes[card].y, set.rects[card])) {
			for (int placed = 0; placed < card; placed++) {
				packer.release(set.rects[placed]);
			}
			return false;
		}
	}
	return true;
}

void RayTracingSurfaceCache::_place_card_set(uint32_t p_set, uint64_t p_frame) {
	CardSet &set = card_sets[p_set];
	set.last_attempt = p_frame;
	set.allocated = _allocate_rects(p_set);
	if (!set.allocated && p_frame - last_eviction >= KEEP_FRAMES) {
		_evict(p_frame);
		set.allocated = _allocate_rects(p_set);
	}
	if (!set.allocated) {
		atlas_full_count++;
		return;
	}

	CardSetGPU &gpu = card_sets_gpu[p_set];
	for (int card = 0; card < CARD_COUNT; card++) {
		const Rect &r = set.rects[card];
		gpu.rects[card][0] = uint32_t(r.x) | (uint32_t(r.y) << 16);
		gpu.rects[card][1] = uint32_t(r.w) | (uint32_t(r.h) << 16);
	}
	gpu_dirty = true;
	pending.push_back(p_set);
}

// Drops the card sets nothing has asked for lately: their meshes were freed, hidden or streamed out.
void RayTracingSurfaceCache::_evict(uint64_t p_frame) {
	last_eviction = p_frame;
	for (uint32_t i = 0; i < card_sets.size(); i++) {
		CardSet &set = card_sets[i];
		if (!set.in_use || p_frame - set.last_used < KEEP_FRAMES) {
			continue;
		}
		if (set.allocated) {
			for (const Rect &rect : set.rects) {
				packer.release(rect);
			}
			pending.erase(i);
			recaptures.erase(i);
		} else {
			atlas_full_count--;
		}
		lookup.erase(set.key);
		set = CardSet();
		card_sets_gpu[i] = CardSetGPU();
		free_card_sets.push_back(i);
	}
	gpu_dirty = true;
}

uint32_t RayTracingSurfaceCache::_hash_materials(const Key &p_key) {
	uint32_t surface_count = 0;
	const RID *mesh_materials = MeshStorage::get_singleton()->mesh_get_surface_count_and_materials(p_key.mesh, surface_count);
	uint32_t h = hash_murmur3_one_32(surface_count);
	for (uint32_t i = 0; mesh_materials && i < surface_count; i++) {
		const RID material = get_surface_material(p_key.material_override, p_key.surface_materials, mesh_materials, i);
		h = hash_murmur3_one_64(material.get_id(), h);
		h = hash_murmur3_one_64(MaterialStorage::get_singleton()->material_get_version(material), h);
	}
	return hash_fmix32(h);
}

void RayTracingSurfaceCache::_capture(uint32_t p_set) {
	CardSet &set = card_sets[p_set];
	set.recapture_queued = false;
	CardSetGPU &gpu = card_sets_gpu[p_set];
	if (!MeshStorage::get_singleton()->owns_mesh(set.key.mesh)) {
		return; // Freed since it was queued.
	}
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
	if (!gpu.ready) {
		gpu.ready = 1;
		gpu_dirty = true;
	}
	set.materials_hash = _hash_materials(set.key);
	set.throttle.captured(RSG::rasterizer->get_frame_number());
}

void RayTracingSurfaceCache::_capture_queue(LocalVector<uint32_t> &r_queue, uint32_t p_max, void (RayTracingSurfaceCache::*p_capture)(uint32_t)) {
	const uint32_t count = MIN(r_queue.size(), p_max);
	for (uint32_t i = 0; i < count; i++) {
		(this->*p_capture)(r_queue[i]);
	}
	// Keep the queue in order (first seen, first captured).
	for (uint32_t i = count; i < r_queue.size(); i++) {
		r_queue[i - count] = r_queue[i];
	}
	r_queue.resize(r_queue.size() - count);
}

/* ALPHA MASKS */

void RayTracingSurfaceCache::_create_mask_quad() {
	// V goes up with Y, because the material pass does not flip Y: image rows are V. Both windings, so whatever the
	// material culls, one side stays.
	Array arrays;
	arrays.resize(RSE::ARRAY_MAX);
	arrays[RSE::ARRAY_VERTEX] = PackedVector3Array{ Vector3(0, 1, 0), Vector3(1, 1, 0), Vector3(1, 0, 0), Vector3(0, 0, 0) };
	arrays[RSE::ARRAY_NORMAL] = PackedVector3Array{ Vector3(0, 0, 1), Vector3(0, 0, 1), Vector3(0, 0, 1), Vector3(0, 0, 1) };
	arrays[RSE::ARRAY_TANGENT] = PackedFloat32Array{ 1, 0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 1 };
	const PackedVector2Array uvs{ Vector2(0, 1), Vector2(1, 1), Vector2(1, 0), Vector2(0, 0) };
	arrays[RSE::ARRAY_TEX_UV] = uvs;
	arrays[RSE::ARRAY_TEX_UV2] = uvs;
	arrays[RSE::ARRAY_INDEX] = PackedInt32Array{ 0, 1, 2, 0, 2, 3, 0, 2, 1, 0, 3, 2 };

	RenderingServerTypes::SurfaceData surface;
	const Error err = RenderingServer::get_singleton()->mesh_create_surface_data_from_arrays(&surface, RSE::PRIMITIVE_TRIANGLES, arrays);
	ERR_FAIL_COND(err != OK);

	MeshStorage *mesh_storage = MeshStorage::get_singleton();
	mask_quad = mesh_storage->mesh_allocate();
	mesh_storage->mesh_initialize(mask_quad);
	mesh_storage->mesh_add_surface(mask_quad, surface);
}

void RayTracingSurfaceCache::_grow_mask_array(uint32_t p_capacity) {
	RenderingDevice *rd = RD::get_singleton();
	RD::TextureFormat tf;
	tf.width = MASK_SIZE;
	tf.height = MASK_SIZE;
	tf.array_layers = p_capacity;
	tf.texture_type = RD::TEXTURE_TYPE_2D_ARRAY;
	tf.format = RD::DATA_FORMAT_R8G8B8A8_UNORM;
	tf.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
	RID array = rd->texture_create(tf, RD::TextureView());
	ERR_FAIL_COND(array.is_null());
	rd->set_resource_name(array, "Ray Tracing Alpha Masks");
	if (mask_array.is_valid()) {
		for (uint32_t i = 0; i < mask_capacity; i++) {
			rd->texture_copy(mask_array, array, Vector3(), Vector3(), Vector3(MASK_SIZE, MASK_SIZE, 1), 0, 0, i, i);
		}
		rd->free_rid(mask_array);
	}
	mask_array = array;
	mask_capacity = p_capacity;
}

uint32_t RayTracingSurfaceCache::get_alpha_mask(RID p_material) {
	ERR_FAIL_COND_V(!initialized, INVALID);
	HashMap<RID, uint32_t>::Iterator E = mask_lookup.find(p_material);
	if (E) {
		Mask &mask = masks[E->value];
		if (!mask.captured) {
			return INVALID;
		}
		if (!mask.recapture_queued && MaterialStorage::get_singleton()->material_get_version(p_material) != mask.material_version && mask.throttle.is_due(RSG::rasterizer->get_frame_number())) {
			mask.recapture_queued = true;
			mask_recaptures.push_back(E->value);
		}
		return E->value;
	}

	uint32_t layer = masks.size();
	if (layer < MAX_MASKS) {
		masks.push_back(Mask());
	} else {
		// Full: take over the layer of a material that no longer exists.
		for (layer = 0; layer < MAX_MASKS; layer++) {
			if (masks[layer].captured && !MaterialStorage::get_singleton()->owns_material(masks[layer].material)) {
				break;
			}
		}
		if (layer == MAX_MASKS) {
			WARN_PRINT_ONCE(vformat("Ray tracing: more than %d materials with transparency in use. The rest are traced as if they were opaque.", MAX_MASKS));
			return INVALID;
		}
		mask_lookup.erase(masks[layer].material);
	}

	masks[layer] = Mask();
	masks[layer].material = p_material;
	mask_lookup.insert(p_material, layer);
	pending_masks.push_back(layer);
	return INVALID;
}

void RayTracingSurfaceCache::_capture_mask(uint32_t p_layer) {
	Mask &mask = masks[p_layer];
	mask.captured = true; // Also if it fails below, so the layer of a freed material can be reused.
	mask.recapture_queued = false;
	mask.material_version = MaterialStorage::get_singleton()->material_get_version(mask.material);
	mask.throttle.captured(RSG::rasterizer->get_frame_number());
	if (!MaterialStorage::get_singleton()->owns_material(mask.material)) {
		return; // Freed since it was queued.
	}
	RenderGeometryInstance *instance = capturer->card_instance_create(mask_quad, mask.material, Vector<RID>());
	ERR_FAIL_NULL(instance);

	Projection projection;
	projection.set_orthogonal(-0.5, 0.5, -0.5, 0.5, 0.5, 1.5);
	const Transform3D cam(Basis(), Vector3(0.5, 0.5, 1.0));
	capturer->card_render(instance, cam, projection, scratch_framebuffer, Rect2i(0, 0, MASK_SIZE, MASK_SIZE));
	RD::get_singleton()->texture_copy(scratch_textures[0], mask_array, Vector3(), Vector3(), Vector3(MASK_SIZE, MASK_SIZE, 1), 0, 0, 0, p_layer);
	capturer->card_instance_free(instance);
}

void RayTracingSurfaceCache::update() {
	if (!initialized) {
		return;
	}

	if (!pending_masks.is_empty()) {
		if (mask_quad.is_null()) {
			_create_mask_quad(); // Not in init(): adding a mesh surface needs every storage to be up.
		}
		if (mask_capacity < masks.size()) {
			_grow_mask_array(MIN(Math::next_power_of_2(masks.size()), MAX_MASKS));
		}
		RD::get_singleton()->draw_command_begin_label("Ray Tracing Alpha Mask Capture");
		// All at once: there are few, and until its mask is there a material is traced as solid.
		for (uint32_t layer : pending_masks) {
			_capture_mask(layer);
		}
		pending_masks.clear();
		RD::get_singleton()->draw_command_end_label();
	}

	if (!pending.is_empty()) {
		RD::get_singleton()->draw_command_begin_label("Ray Tracing Card Capture");
		_capture_queue(pending, CAPTURES_PER_FRAME, &RayTracingSurfaceCache::_capture);
		RD::get_singleton()->draw_command_end_label();
	}

	if (!recaptures.is_empty() || !mask_recaptures.is_empty()) {
		RD::get_singleton()->draw_command_begin_label("Ray Tracing Material Recapture");
		recapture_count += MIN(recaptures.size(), uint32_t(RECAPTURES_PER_FRAME)) + MIN(mask_recaptures.size(), uint32_t(RECAPTURES_PER_FRAME));
		_capture_queue(recaptures, RECAPTURES_PER_FRAME, &RayTracingSurfaceCache::_capture);
		_capture_queue(mask_recaptures, RECAPTURES_PER_FRAME, &RayTracingSurfaceCache::_capture_mask);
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
	stats.card_sets = card_sets.size() - free_card_sets.size();
	stats.pending = pending.size() + recaptures.size();
	stats.recaptures = recapture_count;
	stats.alpha_masks = masks.size();
	stats.atlas_full = atlas_full_count;
	stats.atlas_used = float(packer.get_used_height()) / float(ATLAS_SIZE);
	return stats;
}
