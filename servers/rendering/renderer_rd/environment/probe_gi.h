/**************************************************************************/
/*  probe_gi.h                                                            */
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

#include "core/math/random_pcg.h"
#include "core/templates/local_vector.h"
#include "core/templates/rid_owner.h"
#include "servers/rendering/renderer_rd/environment/sky.h"
#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/shaders/environment/probe_gi.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/environment/probe_gi_trace_rt.glsl.gen.h"
#include "servers/rendering/rendering_device.h"
#include "servers/rendering/rendering_server_types.h"

namespace RendererRD {

class RayTracingScene;

// Probe GI volumes: boxes filled with a grid of irradiance probes that are relit every frame (DDGI, Majercik et al.
// 2019). Each probe traces rays in compute, lights the hits with the volume's lights (shadow rays included), the sky
// and last frame's probes (infinite bounces), and keeps octahedral irradiance plus distance moments so surfaces never
// see probes through walls. A screen pass then writes the result into the GI ambient/reflection buffers that the
// Forward+ scene shader already reads, and ray traced passes light their hits from the same probes.
//
// The rays go through the scenario's TLAS with ray queries when RayTracingScene has one, else through a BVH of the
// volume's static triangles.
class ProbeGI {
public:
	static constexpr int MAX_VOLUMES = 8;
	static constexpr int IRRADIANCE_TILE = 8;
	static constexpr int DEPTH_TILE = 16;
	static constexpr int MAX_PROBES = 64 * 64 * 64;
	static constexpr int MAX_LIGHTS = 64;
	static constexpr int LIGHT_FLOATS = 16;

	// Matches VolumeData in probe_gi_inc.glsl (std140, 304 bytes).
	struct VolumeUBO {
		float to_world[16];
		float to_local[16];

		float half_size[3];
		float energy;

		int32_t probe_counts[3];
		int32_t rays_per_probe;

		float probe_spacing[3];
		float normal_bias;

		float view_bias;
		float hysteresis;
		float max_depth;
		float blend_distance;

		float bounce;
		float sky_energy;
		uint32_t sky_mode;
		uint32_t light_count;

		float sky_color_or_orientation[4];

		float sky_border_size[2];
		float specular_energy;
		float specular_roughness_start;

		float ray_rotation[12];

		uint32_t probe_offset;
		uint32_t probe_update_count;
		uint32_t probe_count;
		uint32_t node_count;
	};
	static_assert(sizeof(VolumeUBO) == 304);

	struct BVHNode {
		float min[3];
		uint32_t right_or_first;
		float max[3];
		uint32_t count;
	};

	struct GPUTriangle {
		float v0[3];
		uint32_t albedo;
		float e1[3];
		uint32_t emission_rg;
		float e2[3];
		uint32_t emission_b_flags;
	};

	struct ApplyPushConstant {
		float proj_info[4];

		float z_near;
		float z_far;
		uint32_t volume_count;
		uint32_t view_index;

		uint32_t orthogonal;
		uint32_t half_res;
		uint32_t use_full_projection_matrix;
		uint32_t pad;
	};

	// What a shader needs to sample the probes at any world position (see probe_volume_sample in probe_gi_inc.glsl).
	struct ActiveVolumes {
		uint32_t count = 0;
		VolumeUBO ubos[MAX_VOLUMES] = {};
		RID irradiance[MAX_VOLUMES];
		RID depth[MAX_VOLUMES];
		RID offsets[MAX_VOLUMES];
		LocalVector<float> lights[MAX_VOLUMES]; // LIGHT_FLOATS each.
		RID sky; // The radiance octmap that rays leaving the scene see, null if there is none.
	};

	// Inputs for the per-pixel pass; GI::process_gi owns the buffers.
	struct ApplyTargets {
		RID depth;
		RID normal_roughness;
		RID ambient;
		RID reflection;
		RID scene_data_ubo;
		Size2i size;
	};

private:
	enum Mode {
		MODE_TRACE,
		MODE_BLEND_IRRADIANCE,
		MODE_BLEND_IRRADIANCE_SKY,
		MODE_BLEND_DEPTH,
		MODE_BORDER_IRRADIANCE,
		MODE_BORDER_DEPTH,
		MODE_RELOCATE,
		MODE_APPLY,
		MODE_MAX
	};

	struct Volume {
		Transform3D transform;
		RenderingServerTypes::ProbeGIVolumeParams params;

		RID irradiance_atlas;
		RID depth_atlas;
		RID probe_offsets;
		RID ray_data;
		Vector3i allocated_counts;
		int allocated_ray_width = 0;
		int allocated_ray_height = 0;
		bool needs_clear = true;

		// Geometry not in the BVH yet: it is built when the software path first traces it, so never if the TLAS is used.
		bool geometry_pending = false;
		PackedVector3Array pending_triangles;
		PackedColorArray pending_albedo;
		PackedColorArray pending_emission;
		PackedByteArray pending_flags;
		RID bvh_buffer;
		RID triangle_buffer;
		uint32_t node_count = 0;
		RID light_buffer;
		uint32_t light_count = 0;
		RID sky; // The radiance octmap of the last relight.
		LocalVector<float> lights; // What light_buffer holds, for the passes that light ray hits.
		RID ubo;

		uint32_t probe_offset = 0;
		uint32_t sky_refresh_left = 0;
		VolumeUBO last_ubo = {};
		uint64_t last_update_frame = UINT64_MAX;
	};

	mutable RID_Owner<Volume, true> volume_owner;
	RID current_scenario;

	ProbeGiShaderRD shader;
	RID shader_version;
	PipelineDeferredRD pipelines[MODE_MAX];
	// Only compiled where ray queries work.
	ProbeGiTraceRtShaderRD trace_rt_shader;
	RID trace_rt_shader_version;
	PipelineDeferredRD trace_rt_pipeline;
	RID apply_ubo;
	RID dummy_buffer;
	RandomPCG rng;
	bool sky_uses_octmap_array = false;

	void _free_volume_resources(Volume *p_volume);
	void _ensure_textures(Volume *p_volume);
	void _build_bvh(Volume *p_volume);
	void _fill_ubo(Volume *p_volume, VolumeUBO &r_ubo) const;
	static void _store_matrix(const Transform3D &p_transform, float *r_out);

public:
	void init(SkyRD *p_sky);
	// Compiles the ray query trace pass. Only call if RayTracingScene is enabled, with its shader defines.
	void init_ray_tracing(const String &p_scene_defines);
	void free();

	bool owns_volume(RID p_rid) const { return volume_owner.owns(p_rid); }
	RID volume_allocate();
	void volume_initialize(RID p_rid);
	void volume_free(RID p_rid);
	void volume_set_transform(RID p_volume, const Transform3D &p_transform);
	void volume_set_params(RID p_volume, const RenderingServerTypes::ProbeGIVolumeParams &p_params);
	void volume_set_geometry(RID p_volume, const PackedVector3Array &p_triangles, const PackedColorArray &p_albedo, const PackedColorArray &p_emission, const PackedByteArray &p_flags);
	void volume_set_lights(RID p_volume, const PackedFloat32Array &p_lights);
	void volume_reset(RID p_volume);
	Ref<Image> volume_get_irradiance_image(RID p_volume) const;
	// Per-probe world offsets from relocation (RGBA32F, one texel per probe in the atlas tile layout).
	Ref<Image> volume_get_offsets_image(RID p_volume) const;

	// The world being rendered. Everything below only sees its volumes.
	void set_current_scenario(RID p_scenario) { current_scenario = p_scenario; }
	RID get_current_scenario() const { return current_scenario; }

	bool has_enabled_volumes() const;
	// Enabled and updated at least once, so they have something to show.
	bool has_active_volumes() const;
	// The active volumes, smallest first: a room volume wins over the street volume around it.
	void get_active_volumes(ActiveVolumes &r_volumes) const;
	// Relights every enabled volume once per frame (other viewports of the same world reuse the result).
	void update(RID p_environment, SkyRD::Sky *p_sky, const RayTracingScene *p_ray_tracing_scene);
	// Blends the volumes into the ambient/reflection buffers of one view.
	void apply(const ApplyTargets &p_targets, const ApplyPushConstant &p_push_constant);
};

// The volumes around one view as probe_gi_volumes_inc.glsl reads them, for shaders that sample the probes at any position.
// There whether or not ray tracing is, so that every pass that shades with the probes binds the same buffers.
class ProbeVolumeUniforms {
	// Matches RTProbeVolumes in probe_gi_volumes_inc.glsl (std140).
	struct UBO {
		ProbeGI::VolumeUBO volumes[ProbeGI::MAX_VOLUMES];
		uint32_t count;
		uint32_t pad[3];
	};

	ProbeGI::ActiveVolumes volumes;
	bool radiance_array = false;
	RID ubo;
	RID lights_buffer; // ProbeGI::MAX_LIGHTS per volume.

public:
	void init(bool p_radiance_array);
	void free();

	// Call once the probes are relit, for every view (the textures may be gone by the next).
	void set_volumes(const ProbeGI::ActiveVolumes &p_volumes);
	bool has_volumes() const { return volumes.count > 0; }

	// Bindings 14 to 20.
	Vector<RD::Uniform> get_uniforms() const;
};

} // namespace RendererRD
