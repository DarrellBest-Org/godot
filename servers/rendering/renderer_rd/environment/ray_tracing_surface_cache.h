/**************************************************************************/
/*  ray_tracing_surface_cache.h                                           */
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

#include "core/math/aabb.h"
#include "core/templates/hash_map.h"
#include "core/templates/local_vector.h"
#include "servers/rendering/rendering_device.h"

class RenderGeometryInstance;

namespace RendererRD {

// Captures what a mesh's materials output, for ray tracing (R7 step 2): the Lumen-style surface cache.
//
// Ray traced passes need the albedo and emission of whatever a ray hits, and a material is only known to its own
// shader. So each mesh (with its material set) is drawn once from the six sides of its local bounding box with
// orthographic cameras through the scene shader's material pass, and the six "cards" (albedo, emission and depth)
// are kept in one atlas. A hit picks the card that faces its normal and checks the stored depth to reject parts of
// the card that something else covered. Cards are lighting independent and in the mesh's own space, so moving an
// instance never recaptures it. Changing one of its materials does (see MaterialStorage::material_get_version for what
// counts as a change), a few card sets per frame, and less and less often if the material keeps changing.
//
// Materials with holes (alpha scissor, alpha, discard) also get an alpha mask: the material drawn once on a quad that
// spans UV 0 to 1. Cards cannot tell a ray where the holes are: a tree's card has a texel every few centimetres and
// only sees the outermost leaves, while leaf textures are shared by every leaf, so a small mask in UV space is both
// sharper and right for the leaves inside. It is only as good as the UVs: alpha that comes from vertex colours, world
// position or time is captured as the quad sees it.
class RayTracingSurfaceCache {
public:
	static constexpr uint32_t INVALID = 0xFFFFFFFF;
	static constexpr int CARD_COUNT = 6;
	static constexpr int ATLAS_SIZE = 2048;
	static constexpr int MAX_CARD = 128; // Texels along a card's longest side.
	static constexpr int MIN_CARD = 4;
	static constexpr float TEXELS_PER_UNIT = 32.0f; // Target density for small meshes (about 3 cm).
	static constexpr int CAPTURES_PER_FRAME = 16;
	static constexpr int RECAPTURES_PER_FRAME = 4; // Because of changed materials: card sets, and as many masks.
	static constexpr uint64_t KEEP_FRAMES = 60; // Cards unseen for this long give up their room when the atlas is full.

	static constexpr int MASK_SIZE = 256;
	static constexpr uint32_t MIN_MASKS = 8; // Layers the mask array starts with; it doubles up to MAX_MASKS.
	static constexpr uint32_t MAX_MASKS = 128; // 32 MiB.
	static_assert(MASK_SIZE <= MAX_CARD * 2, "Masks are drawn in the cards' scratch target.");

	// Matches RTCardSet in ray_tracing_scene_inc.glsl (std430, 80 bytes).
	struct CardSetGPU {
		float aabb_min[3] = {};
		float margin = 0.0f; // Distance from each card's camera to its face of the box.
		float aabb_size[3] = {};
		uint32_t ready = 0;
		uint32_t rects[CARD_COUNT][2] = {}; // Per card: x | y << 16, width | height << 16 (atlas texels).
	};
	static_assert(sizeof(CardSetGPU) == 80);

	// The six cards: axis a = card / 2, card % 2 == 0 looks at the +a face (from outside, towards -a).
	// On a card, u runs along axis (a + 1) % 3 and v along (a + 2) % 3; -a cards are mirrored in u.
	static int card_axis(int p_card) { return p_card / 2; }
	static bool card_positive(int p_card) { return (p_card % 2) == 0; }

	struct Rect {
		int x = 0;
		int y = 0;
		int w = 0;
		int h = 0;
	};

	// Shelf packer for card rects (1 texel of padding around each). Shelves are sorted by y and leave no gaps.
	class Packer {
		struct Span {
			int x = 0;
			int w = 0;
		};
		struct Shelf {
			int y = 0;
			int height = 0;
			LocalVector<Span> free_spans; // Sorted by x, never adjacent.
		};
		LocalVector<Shelf> shelves;
		int size = 0;
		int next_y = 0;

		bool _is_empty(const Shelf &p_shelf) const { return p_shelf.free_spans.size() == 1 && p_shelf.free_spans[0].w == size; }
		bool _place(Shelf &p_shelf, int p_w, int p_h, Rect &r_rect);

	public:
		void reset(int p_size);
		bool allocate(int p_w, int p_h, Rect &r_rect);
		void release(const Rect &p_rect);
		int get_used_height() const { return next_y; }
	};

	// Decides when something whose material changed is captured again: at once if the material had been left alone, but
	// at longer and longer intervals if it changes again right after every capture, as animated parameters do.
	class RecaptureThrottle {
		uint64_t captured_frame = 0;
		uint32_t interval = MIN_INTERVAL;
		bool changed = false; // Since the capture.

	public:
		static constexpr uint32_t MIN_INTERVAL = 4;
		static constexpr uint32_t MAX_INTERVAL = 64;

		void captured(uint64_t p_frame) {
			captured_frame = p_frame;
			changed = false;
		}
		// Call every frame while the capture is out of date. Returns whether it is time for another.
		bool is_due(uint64_t p_frame) {
			const uint64_t since = p_frame - captured_frame;
			if (!changed) {
				changed = true;
				interval = since < interval * 2 ? MIN(interval * 2, MAX_INTERVAL) : MIN_INTERVAL;
			}
			return since >= interval;
		}
	};

	// The material a surface is drawn with: the instance's override, the instance's own for the surface, or the mesh's.
	static RID get_surface_material(RID p_material_override, const Vector<RID> &p_surface_materials, const RID *p_mesh_materials, uint32_t p_surface) {
		if (p_material_override.is_valid()) {
			return p_material_override;
		}
		if (p_surface < uint32_t(p_surface_materials.size()) && p_surface_materials[p_surface].is_valid()) {
			return p_surface_materials[p_surface];
		}
		return p_mesh_materials[p_surface];
	}

	// Card sizes (in texels) for a box, from its extent along each card's u and v axes.
	static void card_sizes(const Vector3 &p_size, Size2i r_sizes[CARD_COUNT]);

	struct Stats {
		uint32_t card_sets = 0;
		uint32_t pending = 0;
		uint64_t recaptures = 0; // Card sets and masks captured again since the start.
		uint32_t atlas_full = 0; // Card sets that found no room and use material constants.
		float atlas_used = 0.0f; // Fraction of atlas rows in use.
		uint32_t alpha_masks = 0;
	};

	// What the cache needs from the scene renderer: a standalone instance of a mesh, and the material pass.
	class Capturer {
	public:
		virtual RenderGeometryInstance *card_instance_create(RID p_mesh, RID p_material_override, const Vector<RID> &p_surface_materials) = 0;
		virtual void card_instance_free(RenderGeometryInstance *p_instance) = 0;
		virtual void card_render(RenderGeometryInstance *p_instance, const Transform3D &p_cam_transform, const Projection &p_projection, RID p_framebuffer, const Rect2i &p_region) = 0;
		virtual ~Capturer() {}
	};

private:
	struct Key {
		RID mesh;
		RID material_override;
		Vector<RID> surface_materials;

		bool operator==(const Key &p_other) const {
			return mesh == p_other.mesh && material_override == p_other.material_override && surface_materials == p_other.surface_materials;
		}
		uint32_t hash() const;
	};
	struct KeyHasher {
		static uint32_t hash(const Key &p_key) { return p_key.hash(); }
	};

	struct CardSet {
		Key key;
		AABB aabb;
		Rect rects[CARD_COUNT];
		bool allocated = false;
		bool in_use = false; // False for the slot of an evicted set.
		uint64_t last_used = 0; // Frame.
		uint64_t last_attempt = 0; // Frame it last asked for room.
		uint32_t materials_hash = 0; // Of the materials and their versions when it was captured.
		RecaptureThrottle throttle;
		bool recapture_queued = false;
	};

	Capturer *capturer = nullptr;
	bool initialized = false;

	HashMap<Key, uint32_t, KeyHasher> lookup;
	LocalVector<CardSet> card_sets;
	LocalVector<CardSetGPU> card_sets_gpu;
	LocalVector<uint32_t> free_card_sets;
	uint64_t last_eviction = 0;
	LocalVector<uint32_t> pending;
	LocalVector<uint32_t> recaptures; // Card sets whose materials changed.
	uint64_t recapture_count = 0;
	uint32_t atlas_full_count = 0;
	bool gpu_dirty = false;

	Packer packer;

	struct Mask {
		RID material;
		bool captured = false;
		uint64_t material_version = 0; // When it was captured.
		RecaptureThrottle throttle;
		bool recapture_queued = false;
	};
	HashMap<RID, uint32_t> mask_lookup;
	LocalVector<Mask> masks; // Indexed by layer.
	LocalVector<uint32_t> pending_masks;
	LocalVector<uint32_t> mask_recaptures; // Layers whose material changed.
	RID mask_array; // RGBA8 array, the material's albedo and alpha over UV 0 to 1.
	uint32_t mask_capacity = 0;
	RID mask_quad;

	// Atlas (sampled by ray traced passes).
	RID albedo_atlas; // RGBA8, alpha = coverage.
	RID emission_atlas; // RGBA16F.
	RID depth_atlas; // R32F, distance from the card's camera.
	RID card_buffer;
	uint32_t card_buffer_capacity = 0;

	// Scratch target the cards are drawn into before they are copied to the atlas.
	RID scratch_textures[6];
	RID scratch_framebuffer;

	bool _allocate_rects(uint32_t p_set);
	void _place_card_set(uint32_t p_set, uint64_t p_frame);
	void _evict(uint64_t p_frame);
	static uint32_t _hash_materials(const Key &p_key);
	void _capture(uint32_t p_set);
	// Captures the first p_max of a queue and removes them.
	void _capture_queue(LocalVector<uint32_t> &r_queue, uint32_t p_max, void (RayTracingSurfaceCache::*p_capture)(uint32_t));
	void _create_mask_quad();
	void _grow_mask_array(uint32_t p_capacity);
	void _capture_mask(uint32_t p_layer);

public:
	void init(Capturer *p_capturer);
	void free();
	bool is_initialized() const { return initialized; }

	// Card set of a mesh drawn with these materials; queues its capture the first time and when a material has
	// changed. INVALID if the mesh has no usable bounds. Asking keeps the cards alive: see KEEP_FRAMES.
	uint32_t get_card_set(RID p_mesh, const AABB &p_aabb, RID p_material_override, const Vector<RID> &p_surface_materials);
	// Layer of a material's alpha mask; queues its capture the first time and when it has changed. INVALID until it is captured, or if every
	// layer is taken.
	uint32_t get_alpha_mask(RID p_material);
	// Captures pending masks and up to CAPTURES_PER_FRAME pending card sets, then up to RECAPTURES_PER_FRAME of each
	// again whose materials changed, and uploads the card buffer.
	void update();
	// Forgets every card (the atlas is repacked as meshes come back into view).
	void clear();

	RID get_albedo_atlas() const { return albedo_atlas; }
	RID get_emission_atlas() const { return emission_atlas; }
	RID get_depth_atlas() const { return depth_atlas; }
	RID get_card_buffer() const { return card_buffer; }
	RID get_mask_array() const { return mask_array; }

	Stats get_stats() const;
};

} // namespace RendererRD
