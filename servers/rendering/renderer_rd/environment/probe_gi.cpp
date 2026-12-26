/**************************************************************************/
/*  probe_gi.cpp                                                          */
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

#include "probe_gi.h"

#include "core/math/math_funcs.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_scene.h"
#include "servers/rendering/renderer_rd/renderer_scene_render_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"
#include "servers/rendering/rendering_server_globals.h"

using namespace RendererRD;

/* BVH BUILD (CPU) */

namespace {

struct BuildPrim {
	AABB box;
	Vector3 centroid;
	uint32_t index;
};

class BVHBuilder {
	static constexpr int BINS = 12;
	static constexpr int LEAF_SIZE = 4;
	static constexpr int MAX_DEPTH = 40;

	LocalVector<BuildPrim> &prims;

	static float _area(const AABB &p_box) {
		const Vector3 s = p_box.size;
		return 2.0f * (s.x * s.y + s.y * s.z + s.z * s.x);
	}

	uint32_t _build(uint32_t p_begin, uint32_t p_end, int p_depth) {
		AABB box = prims[p_begin].box;
		AABB centroid_box(prims[p_begin].centroid, Vector3());
		for (uint32_t i = p_begin + 1; i < p_end; i++) {
			box.merge_with(prims[i].box);
			centroid_box.expand_to(prims[i].centroid);
		}

		const uint32_t node_index = nodes.size();
		nodes.push_back(ProbeGI::BVHNode());
		auto write_leaf = [&]() {
			ProbeGI::BVHNode &n = nodes[node_index];
			for (int a = 0; a < 3; a++) {
				n.min[a] = box.position[a];
				n.max[a] = box.position[a] + box.size[a];
			}
			n.right_or_first = p_begin;
			n.count = p_end - p_begin;
		};

		const uint32_t count = p_end - p_begin;
		if (count <= LEAF_SIZE || p_depth >= MAX_DEPTH) {
			write_leaf();
			return node_index;
		}

		// Binned SAH on the widest centroid axis.
		const int axis = centroid_box.get_longest_axis_index();
		const float c_min = centroid_box.position[axis];
		const float c_extent = centroid_box.size[axis];
		uint32_t mid = p_begin + count / 2;
		if (c_extent > 1e-6f) {
			AABB bin_box[BINS];
			uint32_t bin_count[BINS] = {};
			for (uint32_t i = p_begin; i < p_end; i++) {
				int b = MIN(BINS - 1, int((prims[i].centroid[axis] - c_min) / c_extent * BINS));
				bin_box[b] = bin_count[b] ? bin_box[b].merge(prims[i].box) : prims[i].box;
				bin_count[b]++;
			}
			float best_cost = Math::INF;
			int best_split = -1;
			for (int s = 1; s < BINS; s++) {
				AABB lb, rb;
				uint32_t lc = 0, rc = 0;
				for (int b = 0; b < s; b++) {
					if (bin_count[b]) {
						lb = lc ? lb.merge(bin_box[b]) : bin_box[b];
						lc += bin_count[b];
					}
				}
				for (int b = s; b < BINS; b++) {
					if (bin_count[b]) {
						rb = rc ? rb.merge(bin_box[b]) : bin_box[b];
						rc += bin_count[b];
					}
				}
				if (lc == 0 || rc == 0) {
					continue;
				}
				const float cost = _area(lb) * lc + _area(rb) * rc;
				if (cost < best_cost) {
					best_cost = cost;
					best_split = s;
				}
			}
			if (best_split > 0) {
				uint32_t i = p_begin, j = p_end;
				while (i < j) {
					int b = MIN(BINS - 1, int((prims[i].centroid[axis] - c_min) / c_extent * BINS));
					if (b < best_split) {
						i++;
					} else {
						j--;
						SWAP(prims[i], prims[j]);
					}
				}
				mid = i;
			}
		}
		if (mid == p_begin || mid == p_end) {
			// Degenerate split (all centroids equal): halve by order.
			mid = p_begin + count / 2;
		}

		_build(p_begin, mid, p_depth + 1); // Left child lands at node_index + 1.
		const uint32_t right = _build(mid, p_end, p_depth + 1);
		ProbeGI::BVHNode &n = nodes[node_index];
		for (int a = 0; a < 3; a++) {
			n.min[a] = box.position[a];
			n.max[a] = box.position[a] + box.size[a];
		}
		n.right_or_first = right;
		n.count = 0;
		return node_index;
	}

public:
	LocalVector<ProbeGI::BVHNode> nodes;

	explicit BVHBuilder(LocalVector<BuildPrim> &p_prims) :
			prims(p_prims) {}

	void build() {
		if (prims.size()) {
			_build(0, prims.size(), 0);
		}
	}
};

uint32_t pack_unorm4x8(const Color &p_color) {
	const uint32_t r = CLAMP(int(p_color.r * 255.0f + 0.5f), 0, 255);
	const uint32_t g = CLAMP(int(p_color.g * 255.0f + 0.5f), 0, 255);
	const uint32_t b = CLAMP(int(p_color.b * 255.0f + 0.5f), 0, 255);
	const uint32_t a = CLAMP(int(p_color.a * 255.0f + 0.5f), 0, 255);
	return r | (g << 8) | (b << 16) | (a << 24);
}

} // namespace

/* SETUP */

void ProbeGI::init(SkyRD *p_sky) {
	String defines;
	sky_uses_octmap_array = p_sky->sky_use_octmap_array;
	if (sky_uses_octmap_array) {
		defines += "\n#define USE_RADIANCE_OCTMAP_ARRAY\n";
	}
	Vector<String> modes;
	modes.push_back("\n#define MODE_TRACE\n");
	modes.push_back("\n#define MODE_BLEND_IRRADIANCE\n");
	modes.push_back("\n#define MODE_BLEND_IRRADIANCE\n#define REFRESH_SKY\n");
	modes.push_back("\n#define MODE_BLEND_DEPTH\n");
	modes.push_back("\n#define MODE_BORDER_IRRADIANCE\n");
	modes.push_back("\n#define MODE_BORDER_DEPTH\n");
	modes.push_back("\n#define MODE_RELOCATE\n");
	modes.push_back("\n#define MODE_APPLY\n");
	shader.initialize(modes, defines);
	shader_version = shader.version_create();
	for (int i = 0; i < MODE_MAX; i++) {
		pipelines[i].create_compute_pipeline(shader.version_get_shader(shader_version, i));
	}
	apply_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(VolumeUBO) * MAX_VOLUMES);
	dummy_buffer = RD::get_singleton()->storage_buffer_create(64);
	rng.seed(0x5eed1234);
}

void ProbeGI::init_ray_tracing(const String &p_scene_defines) {
	Vector<String> modes;
	modes.push_back("\n");
	trace_rt_shader.initialize(modes, p_scene_defines);
	trace_rt_shader_version = trace_rt_shader.version_create();
	trace_rt_pipeline.create_compute_pipeline(trace_rt_shader.version_get_shader(trace_rt_shader_version, 0));
}

void ProbeGI::free() {
	for (const RID &rid : volume_owner.get_owned_list()) {
		volume_free(rid);
	}
	for (int i = 0; i < MODE_MAX; i++) {
		pipelines[i].free();
	}
	trace_rt_pipeline.free();
	if (trace_rt_shader_version.is_valid()) {
		trace_rt_shader.version_free(trace_rt_shader_version);
	}
	if (apply_ubo.is_valid()) {
		RD::get_singleton()->free_rid(apply_ubo);
	}
	if (dummy_buffer.is_valid()) {
		RD::get_singleton()->free_rid(dummy_buffer);
	}
	if (shader_version.is_valid()) {
		shader.version_free(shader_version);
	}
}

/* VOLUME API */

RID ProbeGI::volume_allocate() {
	return volume_owner.allocate_rid();
}

void ProbeGI::volume_initialize(RID p_rid) {
	volume_owner.initialize_rid(p_rid, Volume());
	Volume *volume = volume_owner.get_or_null(p_rid);
	volume->ubo = RD::get_singleton()->uniform_buffer_create(sizeof(VolumeUBO));
}

void ProbeGI::_free_volume_resources(Volume *p_volume) {
	RID *rids[] = { &p_volume->irradiance_atlas, &p_volume->depth_atlas, &p_volume->probe_offsets, &p_volume->ray_data, &p_volume->bvh_buffer, &p_volume->triangle_buffer, &p_volume->light_buffer };
	for (RID *rid : rids) {
		if (rid->is_valid()) {
			RD::get_singleton()->free_rid(*rid);
			*rid = RID();
		}
	}
	p_volume->allocated_counts = Vector3i();
	p_volume->allocated_ray_width = 0;
	p_volume->allocated_ray_height = 0;
}

void ProbeGI::volume_free(RID p_rid) {
	Volume *volume = volume_owner.get_or_null(p_rid);
	ERR_FAIL_NULL(volume);
	_free_volume_resources(volume);
	if (volume->ubo.is_valid()) {
		RD::get_singleton()->free_rid(volume->ubo);
	}
	volume_owner.free(p_rid);
}

void ProbeGI::volume_set_transform(RID p_volume, const Transform3D &p_transform) {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL(volume);
	volume->transform = p_transform;
}

void ProbeGI::volume_set_params(RID p_volume, const RenderingServerTypes::ProbeGIVolumeParams &p_params) {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL(volume);
	RenderingServerTypes::ProbeGIVolumeParams params = p_params;
	const int max_texture_size = int(RD::get_singleton()->limit_get(RD::LIMIT_MAX_TEXTURE_SIZE_2D));
	params.probe_counts = RenderingServerTypes::ProbeGIVolumeParams::fit_probe_counts(params.probe_counts, max_texture_size);
	params.rays_per_probe = CLAMP(params.rays_per_probe, 16, 512);
	params.probes_per_frame = CLAMP(params.probes_per_frame, 0, max_texture_size); // One ray-data row per probe.
	params.hysteresis = CLAMP(params.hysteresis, 0.0f, 0.999f);
	params.size = params.size.maxf(0.01);
	volume->params = params;
}

void ProbeGI::volume_set_geometry(RID p_volume, const PackedVector3Array &p_triangles, const PackedColorArray &p_albedo, const PackedColorArray &p_emission, const PackedByteArray &p_flags) {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL(volume);
	const uint32_t tri_count = p_triangles.size() / 3;
	ERR_FAIL_COND_MSG(p_albedo.size() != int(tri_count) || p_emission.size() != int(tri_count) || p_flags.size() != int(tri_count), "Probe GI volume geometry needs one albedo, emission and flag entry per triangle.");

	if (volume->bvh_buffer.is_valid()) {
		RD::get_singleton()->free_rid(volume->bvh_buffer);
		volume->bvh_buffer = RID();
	}
	if (volume->triangle_buffer.is_valid()) {
		RD::get_singleton()->free_rid(volume->triangle_buffer);
		volume->triangle_buffer = RID();
	}
	volume->node_count = 0;
	volume->geometry_pending = tri_count > 0;
	volume->pending_triangles = p_triangles;
	volume->pending_albedo = p_albedo;
	volume->pending_emission = p_emission;
	volume->pending_flags = p_flags;
}

void ProbeGI::_build_bvh(Volume *p_volume) {
	const uint32_t tri_count = p_volume->pending_triangles.size() / 3;
	const Vector3 *v = p_volume->pending_triangles.ptr();
	LocalVector<BuildPrim> prims;
	prims.resize(tri_count);
	for (uint32_t i = 0; i < tri_count; i++) {
		AABB box(v[i * 3], Vector3());
		box.expand_to(v[i * 3 + 1]);
		box.expand_to(v[i * 3 + 2]);
		prims[i].box = box;
		prims[i].centroid = (v[i * 3] + v[i * 3 + 1] + v[i * 3 + 2]) / 3.0;
		prims[i].index = i;
	}
	BVHBuilder builder(prims);
	builder.build();

	LocalVector<GPUTriangle> tris;
	tris.resize(tri_count);
	for (uint32_t i = 0; i < tri_count; i++) {
		const uint32_t src = prims[i].index;
		const Vector3 v0 = v[src * 3];
		const Vector3 e1 = v[src * 3 + 1] - v0;
		const Vector3 e2 = v[src * 3 + 2] - v0;
		GPUTriangle &t = tris[i];
		for (int a = 0; a < 3; a++) {
			t.v0[a] = v0[a];
			t.e1[a] = e1[a];
			t.e2[a] = e2[a];
		}
		t.albedo = pack_unorm4x8(p_volume->pending_albedo[src]);
		const Color em = p_volume->pending_emission[src];
		t.emission_rg = uint32_t(Math::make_half_float(em.r)) | (uint32_t(Math::make_half_float(em.g)) << 16);
		t.emission_b_flags = uint32_t(Math::make_half_float(em.b)) | (uint32_t(p_volume->pending_flags[src]) << 16);
	}

	p_volume->node_count = builder.nodes.size();
	p_volume->bvh_buffer = RD::get_singleton()->storage_buffer_create(builder.nodes.size() * sizeof(BVHNode), Span<uint8_t>((const uint8_t *)builder.nodes.ptr(), builder.nodes.size() * sizeof(BVHNode)));
	p_volume->triangle_buffer = RD::get_singleton()->storage_buffer_create(tris.size() * sizeof(GPUTriangle), Span<uint8_t>((const uint8_t *)tris.ptr(), tris.size() * sizeof(GPUTriangle)));

	p_volume->geometry_pending = false;
	p_volume->pending_triangles.clear();
	p_volume->pending_albedo.clear();
	p_volume->pending_emission.clear();
	p_volume->pending_flags.clear();
}

void ProbeGI::volume_set_lights(RID p_volume, const PackedFloat32Array &p_lights) {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL(volume);
	const uint32_t count = MIN(uint32_t(p_lights.size() / LIGHT_FLOATS), uint32_t(MAX_LIGHTS));
	if (volume->light_buffer.is_null()) {
		volume->light_buffer = RD::get_singleton()->storage_buffer_create(MAX_LIGHTS * LIGHT_FLOATS * sizeof(float));
	}
	if (count) {
		RD::get_singleton()->buffer_update(volume->light_buffer, 0, count * LIGHT_FLOATS * sizeof(float), p_lights.ptr());
	}
	volume->light_count = count;
	volume->lights.resize(count * LIGHT_FLOATS);
	if (count) {
		memcpy(volume->lights.ptr(), p_lights.ptr(), count * LIGHT_FLOATS * sizeof(float));
	}
}

void ProbeGI::volume_reset(RID p_volume) {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL(volume);
	volume->needs_clear = true;
}

Ref<Image> ProbeGI::volume_get_irradiance_image(RID p_volume) const {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL_V(volume, Ref<Image>());
	if (volume->irradiance_atlas.is_null()) {
		return Ref<Image>();
	}
	const Vector3i c = volume->allocated_counts;
	Vector<uint8_t> data = RD::get_singleton()->texture_get_data(volume->irradiance_atlas, 0);
	return Image::create_from_data(c.x * c.z * IRRADIANCE_TILE, c.y * IRRADIANCE_TILE, false, Image::FORMAT_RGBAH, data);
}

Ref<Image> ProbeGI::volume_get_offsets_image(RID p_volume) const {
	Volume *volume = volume_owner.get_or_null(p_volume);
	ERR_FAIL_NULL_V(volume, Ref<Image>());
	if (volume->probe_offsets.is_null()) {
		return Ref<Image>();
	}
	const Vector3i c = volume->allocated_counts;
	Vector<uint8_t> data = RD::get_singleton()->texture_get_data(volume->probe_offsets, 0);
	return Image::create_from_data(c.x * c.z, c.y, false, Image::FORMAT_RGBAF, data);
}

void ProbeGI::_ensure_textures(Volume *p_volume) {
	const Vector3i counts = p_volume->params.probe_counts;
	const int probe_count = counts.x * counts.y * counts.z;
	const int max_rows = int(RD::get_singleton()->limit_get(RD::LIMIT_MAX_TEXTURE_SIZE_2D));
	const int per_frame = MIN(p_volume->params.probes_per_frame > 0 ? MIN(p_volume->params.probes_per_frame, probe_count) : probe_count, max_rows);
	RD *rd = RD::get_singleton();

	if (p_volume->allocated_counts != counts) {
		for (RID *rid : { &p_volume->irradiance_atlas, &p_volume->depth_atlas, &p_volume->probe_offsets }) {
			if (rid->is_valid()) {
				rd->free_rid(*rid);
			}
		}
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_2D;
		tf.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
		tf.format = RD::DATA_FORMAT_R16G16B16A16_SFLOAT;
		tf.width = counts.x * counts.z * IRRADIANCE_TILE;
		tf.height = counts.y * IRRADIANCE_TILE;
		p_volume->irradiance_atlas = rd->texture_create(tf, RD::TextureView());
		rd->set_resource_name(p_volume->irradiance_atlas, "ProbeGI Irradiance Atlas");
		tf.format = RD::DATA_FORMAT_R16G16_SFLOAT;
		tf.width = counts.x * counts.z * DEPTH_TILE;
		tf.height = counts.y * DEPTH_TILE;
		p_volume->depth_atlas = rd->texture_create(tf, RD::TextureView());
		rd->set_resource_name(p_volume->depth_atlas, "ProbeGI Depth Atlas");
		tf.format = RD::DATA_FORMAT_R32G32B32A32_SFLOAT;
		tf.width = counts.x * counts.z;
		tf.height = counts.y;
		p_volume->probe_offsets = rd->texture_create(tf, RD::TextureView());
		rd->set_resource_name(p_volume->probe_offsets, "ProbeGI Probe Offsets");
		p_volume->allocated_counts = counts;
		p_volume->needs_clear = true;
		p_volume->probe_offset = 0;
	}

	if (p_volume->allocated_ray_width != p_volume->params.rays_per_probe || p_volume->allocated_ray_height != per_frame) {
		if (p_volume->ray_data.is_valid()) {
			rd->free_rid(p_volume->ray_data);
		}
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_2D;
		tf.usage_bits = RD::TEXTURE_USAGE_STORAGE_BIT;
		tf.format = RD::DATA_FORMAT_R32G32B32A32_SFLOAT;
		tf.width = p_volume->params.rays_per_probe;
		tf.height = per_frame;
		p_volume->ray_data = rd->texture_create(tf, RD::TextureView());
		rd->set_resource_name(p_volume->ray_data, "ProbeGI Ray Data");
		p_volume->allocated_ray_width = tf.width;
		p_volume->allocated_ray_height = tf.height;
	}

	if (p_volume->needs_clear) {
		rd->texture_clear(p_volume->irradiance_atlas, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(p_volume->depth_atlas, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(p_volume->probe_offsets, Color(0, 0, 0, 0), 0, 1, 0, 1);
		p_volume->sky_refresh_left = 0;
		p_volume->needs_clear = false;
	}
}

void ProbeGI::_store_matrix(const Transform3D &p_transform, float *r_out) {
	MaterialStorage::store_transform(p_transform, r_out);
}

void ProbeGI::_fill_ubo(Volume *p_volume, VolumeUBO &r_ubo) const {
	const RenderingServerTypes::ProbeGIVolumeParams &p = p_volume->params;
	const Vector3i counts = p.probe_counts;
	const Vector3 half = p.size * 0.5;
	const Vector3 spacing = p.size / Vector3(counts - Vector3i(1, 1, 1));

	_store_matrix(p_volume->transform, r_ubo.to_world);
	_store_matrix(p_volume->transform.affine_inverse(), r_ubo.to_local);
	for (int a = 0; a < 3; a++) {
		r_ubo.half_size[a] = half[a];
		r_ubo.probe_counts[a] = counts[a];
		r_ubo.probe_spacing[a] = spacing[a];
	}
	r_ubo.energy = p.energy;
	r_ubo.rays_per_probe = p.rays_per_probe;
	r_ubo.normal_bias = p.normal_bias;
	r_ubo.view_bias = p.view_bias;
	r_ubo.hysteresis = p.hysteresis;
	r_ubo.max_depth = spacing.length() * 1.5f;
	r_ubo.blend_distance = p.blend_distance;
	r_ubo.bounce = p.bounce;
	r_ubo.specular_energy = p.specular_energy;
	r_ubo.specular_roughness_start = p.specular_roughness_start;
	r_ubo.light_count = p_volume->light_buffer.is_valid() ? p_volume->light_count : 0;
	r_ubo.node_count = p_volume->node_count;
	r_ubo.probe_count = counts.x * counts.y * counts.z;
}

bool ProbeGI::has_enabled_volumes() const {
	for (const RID &rid : volume_owner.get_owned_list()) {
		const Volume *volume = volume_owner.get_or_null(rid);
		if (volume && volume->params.enabled && volume->params.scenario == current_scenario) {
			return true;
		}
	}
	return false;
}

bool ProbeGI::has_active_volumes() const {
	for (const RID &rid : volume_owner.get_owned_list()) {
		const Volume *volume = volume_owner.get_or_null(rid);
		if (volume && volume->params.enabled && volume->params.scenario == current_scenario && volume->irradiance_atlas.is_valid()) {
			return true;
		}
	}
	return false;
}

void ProbeGI::get_active_volumes(ActiveVolumes &r_volumes) const {
	struct Entry {
		const Volume *volume;
		float size;
	};
	LocalVector<Entry> entries;
	for (const RID &rid : volume_owner.get_owned_list()) {
		const Volume *volume = volume_owner.get_or_null(rid);
		if (!volume || !volume->params.enabled || volume->irradiance_atlas.is_null()) {
			continue;
		}
		if (volume->params.scenario != current_scenario) {
			continue;
		}
		const Vector3 s = volume->transform.basis.get_scale() * volume->params.size;
		entries.push_back({ volume, s.x * s.y * s.z });
	}
	for (uint32_t i = 1; i < entries.size(); i++) {
		for (uint32_t j = i; j > 0 && entries[j].size < entries[j - 1].size; j--) {
			SWAP(entries[j], entries[j - 1]);
		}
	}
	r_volumes.count = MIN(entries.size(), uint32_t(MAX_VOLUMES));
	r_volumes.sky = r_volumes.count ? entries[0].volume->sky : RID();
	for (uint32_t i = 0; i < r_volumes.count; i++) {
		const Volume *volume = entries[i].volume;
		r_volumes.ubos[i] = volume->last_ubo;
		r_volumes.irradiance[i] = volume->irradiance_atlas;
		r_volumes.depth[i] = volume->depth_atlas;
		r_volumes.offsets[i] = volume->probe_offsets;
		r_volumes.lights[i] = volume->lights;
	}
}

/* UPDATE (relight the probes) */

void ProbeGI::update(RID p_environment, SkyRD::Sky *p_sky, const RayTracingScene *p_ray_tracing_scene) {
	const uint64_t frame = RSG::rasterizer->get_frame_number();
	const bool use_tlas = p_ray_tracing_scene->has_current_tlas();

	RD *rd = RD::get_singleton();
	TextureStorage *texture_storage = TextureStorage::get_singleton();
	MaterialStorage *material_storage = MaterialStorage::get_singleton();
	RendererSceneRenderRD *scene_render = RendererSceneRenderRD::get_singleton();

	// What rays that leave the volume see.
	uint32_t sky_mode = 0;
	float sky_energy = 0.0;
	float sky_data[4] = { 0, 0, 0, 0 };
	float sky_border[2] = { 0, 0 };
	RID sky_texture;
	if (p_environment.is_valid()) {
		sky_energy = scene_render->environment_get_bg_energy_multiplier(p_environment);
		const RSE::EnvironmentBG bg = scene_render->environment_get_background(p_environment);
		if (bg == RSE::ENV_BG_CLEAR_COLOR || bg == RSE::ENV_BG_COLOR) {
			const Color c = bg == RSE::ENV_BG_COLOR ? scene_render->environment_get_bg_color(p_environment) : RSG::texture_storage->get_default_clear_color().srgb_to_linear();
			sky_mode = 1;
			sky_data[0] = c.r;
			sky_data[1] = c.g;
			sky_data[2] = c.b;
		} else if (bg == RSE::ENV_BG_SKY && p_sky && p_sky->radiance.is_valid()) {
			sky_mode = 2;
			sky_texture = p_sky->radiance;
			const Quaternion q = scene_render->environment_get_sky_orientation(p_environment).get_quaternion().inverse();
			sky_data[0] = q.x;
			sky_data[1] = q.y;
			sky_data[2] = q.z;
			sky_data[3] = q.w < 0.0 ? -1.0 : 1.0;
			sky_border[0] = p_sky->uv_border_size;
			sky_border[1] = 1.0 - p_sky->uv_border_size * 2.0;
		}
	}
	if (sky_texture.is_null()) {
		sky_texture = texture_storage->texture_rd_get_default(sky_uses_octmap_array ? TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK : TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	}

	const RID linear_sampler = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID mip_sampler = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR_WITH_MIPMAPS, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);

	for (const RID &rid : volume_owner.get_owned_list()) {
		Volume *volume = volume_owner.get_or_null(rid);
		if (!volume || !volume->params.enabled || volume->last_update_frame == frame) {
			continue;
		}
		if (volume->params.scenario != current_scenario) {
			continue;
		}
		volume->last_update_frame = frame;
		_ensure_textures(volume);
		if (!use_tlas && volume->geometry_pending) {
			_build_bvh(volume);
		}

		VolumeUBO ubo = {};
		_fill_ubo(volume, ubo);
		const uint32_t per_frame = volume->allocated_ray_height;
		ubo.probe_offset = volume->probe_offset;
		ubo.probe_update_count = per_frame;
		volume->probe_offset = (volume->probe_offset + per_frame) % ubo.probe_count;
		volume->sky = sky_texture;
		ubo.sky_mode = sky_mode;
		ubo.sky_energy = sky_energy * volume->params.sky_energy;
		for (int i = 0; i < 4; i++) {
			ubo.sky_color_or_orientation[i] = sky_data[i];
		}
		ubo.sky_border_size[0] = sky_border[0];
		ubo.sky_border_size[1] = sky_border[1];

		// A new random rotation each frame so the fixed ray set covers the sphere over time.
		const Quaternion q = Quaternion(Vector3(rng.randf() * 2.0f - 1.0f, rng.randf() * 2.0f - 1.0f, rng.randf() * 2.0f - 1.0f).normalized(), rng.randf() * Math::TAU);
		const Basis rot(q.normalized());
		for (int r = 0; r < 3; r++) {
			for (int c = 0; c < 3; c++) {
				ubo.ray_rotation[r * 4 + c] = rot.rows[r][c];
			}
			ubo.ray_rotation[r * 4 + 3] = 0.0;
		}
		// A large sky energy step invalidates old sky lighting. Visit each probe once even
		// if the grid takes several frames to refresh or the last batch wraps around.
		const float last_energy = volume->last_ubo.sky_energy;
		if (sky_mode == 0 || sky_mode != volume->last_ubo.sky_mode) {
			volume->sky_refresh_left = 0;
		} else if (Math::abs(ubo.sky_energy - last_energy) > 0.25f * MAX(ubo.sky_energy, last_energy)) {
			volume->sky_refresh_left = ubo.probe_count;
		}
		const uint32_t refresh = MIN(per_frame, volume->sky_refresh_left);
		volume->sky_refresh_left -= refresh;
		ubo.ray_rotation[3] = float(refresh); // Unused w of the first rotation row.
		rd->buffer_update(volume->ubo, 0, sizeof(VolumeUBO), &ubo);
		volume->last_ubo = ubo;

		const RID lights = volume->light_buffer.is_valid() ? volume->light_buffer : dummy_buffer;

		rd->draw_command_begin_label("ProbeGI Update");
		{
			// The inputs of probe_gi_trace_inc.glsl, shared by both trace passes.
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, lights));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 3, volume->ubo));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 4, volume->ray_data));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 5, volume->irradiance_atlas));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 6, volume->depth_atlas));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 7, linear_sampler));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 8, sky_texture));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 9, mip_sampler));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 10, volume->probe_offsets));

			UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
			RID sets[2];
			uint32_t set_count = 0;
			RID pipeline;
			if (use_tlas) {
				const RID trace_shader = trace_rt_shader.version_get_shader(trace_rt_shader_version, 0);
				LocalVector<RD::Uniform> scene_uniforms;
				for (const RD::Uniform &u : p_ray_tracing_scene->get_scene_uniforms(false)) {
					scene_uniforms.push_back(u);
				}
				sets[set_count++] = cache->get_cache_vec(trace_shader, 0, scene_uniforms);
				sets[set_count++] = cache->get_cache_vec(trace_shader, 1, uniforms);
				pipeline = trace_rt_pipeline.get_rid();
			} else {
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, volume->bvh_buffer.is_valid() ? volume->bvh_buffer : dummy_buffer));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, volume->triangle_buffer.is_valid() ? volume->triangle_buffer : dummy_buffer));
				sets[set_count++] = cache->get_cache_vec(shader.version_get_shader(shader_version, MODE_TRACE), 0, uniforms);
				pipeline = pipelines[MODE_TRACE].get_rid();
			}

			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, pipeline);
			for (uint32_t i = 0; i < set_count; i++) {
				rd->compute_list_bind_uniform_set(list, sets[i], i);
			}
			rd->compute_list_dispatch_threads(list, volume->params.rays_per_probe, per_frame, 1);
			rd->compute_list_end();
		}
		// Keep sky visibility accounting out of the steady-state per-ray loop.
		const Mode blend_modes[2] = { refresh > 0 ? MODE_BLEND_IRRADIANCE_SKY : MODE_BLEND_IRRADIANCE, MODE_BLEND_DEPTH };
		const RID atlases[2] = { volume->irradiance_atlas, volume->depth_atlas };
		{
			RD::ComputeListID list = rd->compute_list_begin();
			for (int i = 0; i < 2; i++) {
				const RID s = shader.version_get_shader(shader_version, blend_modes[i]);
				RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache(s, 0,
						RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 3, volume->ubo),
						RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 4, volume->ray_data),
						RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 5, atlases[i]));
				rd->compute_list_bind_compute_pipeline(list, pipelines[blend_modes[i]].get_rid());
				rd->compute_list_bind_uniform_set(list, uniform_set, 0);
				rd->compute_list_dispatch(list, per_frame, 1, 1);
			}
			const RID relocate_shader = shader.version_get_shader(shader_version, MODE_RELOCATE);
			RID relocate_set = UniformSetCacheRD::get_singleton()->get_cache(relocate_shader, 0,
					RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 3, volume->ubo),
					RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 4, volume->ray_data),
					RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 5, volume->probe_offsets));
			rd->compute_list_bind_compute_pipeline(list, pipelines[MODE_RELOCATE].get_rid());
			rd->compute_list_bind_uniform_set(list, relocate_set, 0);
			rd->compute_list_dispatch_threads(list, per_frame, 1, 1);
			rd->compute_list_end();
		}
		const Mode border_modes[2] = { MODE_BORDER_IRRADIANCE, MODE_BORDER_DEPTH };
		{
			RD::ComputeListID list = rd->compute_list_begin();
			for (int i = 0; i < 2; i++) {
				const RID s = shader.version_get_shader(shader_version, border_modes[i]);
				RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache(s, 0,
						RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 3, volume->ubo),
						RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 5, atlases[i]));
				rd->compute_list_bind_compute_pipeline(list, pipelines[border_modes[i]].get_rid());
				rd->compute_list_bind_uniform_set(list, uniform_set, 0);
				rd->compute_list_dispatch(list, per_frame, 1, 1);
			}
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	}
}

/* APPLY (per pixel) */

void ProbeGI::apply(const ApplyTargets &p_targets, const ApplyPushConstant &p_push_constant) {
	ActiveVolumes volumes;
	get_active_volumes(volumes);
	if (volumes.count == 0) {
		return;
	}

	RD *rd = RD::get_singleton();
	TextureStorage *texture_storage = TextureStorage::get_singleton();
	Vector<RID> irradiance;
	Vector<RID> depth;
	Vector<RID> offsets;
	const RID black = texture_storage->texture_rd_get_default(TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	for (uint32_t i = 0; i < MAX_VOLUMES; i++) {
		irradiance.push_back(i < volumes.count ? volumes.irradiance[i] : black);
		depth.push_back(i < volumes.count ? volumes.depth[i] : black);
		offsets.push_back(i < volumes.count ? volumes.offsets[i] : black);
	}
	rd->buffer_update(apply_ubo, 0, sizeof(VolumeUBO) * MAX_VOLUMES, volumes.ubos);

	ApplyPushConstant push_constant = p_push_constant;
	push_constant.volume_count = volumes.count;

	const RID apply_shader = shader.version_get_shader(shader_version, MODE_APPLY);
	const RID linear_sampler = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache(apply_shader, 0,
			RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, apply_ubo),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 1, irradiance),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 2, depth),
			RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 3, linear_sampler),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 4, p_targets.depth),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 5, p_targets.normal_roughness),
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 6, p_targets.ambient),
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 7, p_targets.reflection),
			RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 8, p_targets.scene_data_ubo),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 9, offsets));

	rd->draw_command_begin_label("ProbeGI Apply");
	RD::ComputeListID list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(list, pipelines[MODE_APPLY].get_rid());
	rd->compute_list_bind_uniform_set(list, uniform_set, 0);
	rd->compute_list_set_push_constant(list, &push_constant, sizeof(ApplyPushConstant));
	rd->compute_list_dispatch_threads(list, p_targets.size.x, p_targets.size.y, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}

/* VOLUME UNIFORMS */

void ProbeVolumeUniforms::init(bool p_radiance_array) {
	radiance_array = p_radiance_array;
	const UBO no_volumes = {};
	ubo = RD::get_singleton()->uniform_buffer_create(sizeof(UBO), Span<uint8_t>((const uint8_t *)&no_volumes, sizeof(UBO)));
	lights_buffer = RD::get_singleton()->storage_buffer_create(ProbeGI::MAX_VOLUMES * ProbeGI::MAX_LIGHTS * ProbeGI::LIGHT_FLOATS * sizeof(float));
}

void ProbeVolumeUniforms::free() {
	for (RID *buffer : { &ubo, &lights_buffer }) {
		if (buffer->is_valid()) {
			RD::get_singleton()->free_rid(*buffer);
			*buffer = RID();
		}
	}
}

void ProbeVolumeUniforms::set_volumes(const ProbeGI::ActiveVolumes &p_volumes) {
	const bool upload = p_volumes.count > 0 || volumes.count > 0;
	volumes = p_volumes;
	if (!upload) {
		return; // Most scenes have no volumes, and the buffer already says so.
	}
	UBO data = {};
	for (uint32_t i = 0; i < volumes.count; i++) {
		data.volumes[i] = volumes.ubos[i];
		const uint32_t lights_size = volumes.lights[i].size() * sizeof(float);
		if (lights_size > 0) {
			RD::get_singleton()->buffer_update(lights_buffer, i * ProbeGI::MAX_LIGHTS * ProbeGI::LIGHT_FLOATS * sizeof(float), lights_size, volumes.lights[i].ptr());
		}
	}
	data.count = volumes.count;
	RD::get_singleton()->buffer_update(ubo, 0, sizeof(UBO), &data);
}

Vector<RD::Uniform> ProbeVolumeUniforms::get_uniforms() const {
	TextureStorage *texture_storage = TextureStorage::get_singleton();
	Vector<RD::Uniform> uniforms;
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 14, ubo));
	const RID black = texture_storage->texture_rd_get_default(TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	const RID *probe_textures[3] = { volumes.irradiance, volumes.depth, volumes.offsets };
	for (uint32_t i = 0; i < 3; i++) {
		RD::Uniform textures;
		textures.uniform_type = RD::UNIFORM_TYPE_TEXTURE;
		textures.binding = 15 + i;
		for (uint32_t j = 0; j < ProbeGI::MAX_VOLUMES; j++) {
			textures.append_id(j < volumes.count ? probe_textures[i][j] : black);
		}
		uniforms.push_back(textures);
	}
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 18, lights_buffer));
	// The sky may have replaced its texture since the relight.
	const bool sky_exists = volumes.sky.is_valid() && RD::get_singleton()->texture_is_valid(volumes.sky);
	const RID no_sky = texture_storage->texture_rd_get_default(radiance_array ? TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK : TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 19, sky_exists ? volumes.sky : no_sky));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 20, MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR_WITH_MIPMAPS, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED)));
	return uniforms;
}
