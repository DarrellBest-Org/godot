/**************************************************************************/
/*  ray_tracing_scene.h                                                   */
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

#include "core/os/mutex.h"
#include "core/templates/hash_map.h"
#include "core/templates/local_vector.h"
#include "core/templates/span.h"
#include "servers/rendering/renderer_rd/environment/probe_gi.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_range_allocator.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_surface_cache.h"
#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_debug.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_deform.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_gather.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_reflections.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_sun_shadows.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/renderer_scene_render.h"
#include "servers/rendering/rendering_device.h"

namespace RendererRD {

// Hardware ray tracing scene (R7): every triangle mesh surface gets a BLAS when it is created, and each scenario
// gets a TLAS rebuilt every frame from its visible mesh and multimesh instances (one per item). Ray traced passes (the debug view now; reflections,
// shadows and GI next) bind the TLAS together with the geometry heaps through ray_tracing_scene_inc.glsl.
//
// Geometry lives in three shared GPU heaps (positions, indices, shading attributes) carved up by
// RayTracingRangeAllocator, so a shader can read any hit triangle without bindless buffers. Each BLAS is built
// straight from its range of the position and index heaps.
//
// A mesh instance that a skeleton or blend shapes deform has a vertex range and a BLAS of its own per surface, which
// follow the vertices skinning writes. It shares the mesh's indices, and is traced undeformed until its first update.
//
// Needs RenderingDevice::SUPPORTS_RAY_QUERY and the project setting rendering/ray_tracing/enabled.
class RayTracingScene : public MeshStorage::RayTracingGeometryListener {
public:
	static constexpr uint32_t NO_LIGHTMAP = 0xFF;
	static constexpr uint32_t LIGHTMAP_CAPTURE = 0xFE;
	static constexpr uint32_t MAX_LIGHTMAPS = 8;
	// The TLAS is rebuilt from the CPU every frame, so dense scatters (grass) have to stop somewhere. Costs 64 bytes
	// per instance and frame in flight, plus the TLAS itself. Must fit the 24 bits of a TLAS instance id.
	static constexpr uint32_t MAX_TLAS_INSTANCES = 128 * 1024;

	// InstanceRecord::flags.
	static constexpr uint32_t INSTANCE_FLAG_TWO_SIDED = 1;
	static constexpr uint32_t INSTANCE_FLAG_ALPHA_MASK = 1 << 1;
	static constexpr uint32_t INSTANCE_FLAG_NO_PROBE_RAYS = 1 << 2; // Glass and GI mode Disabled: probe rays pass through.
	static constexpr uint32_t INSTANCE_FLAGS_MASK_LAYER_SHIFT = 16; // Bits 16-31: layer in the alpha mask array.

	// What the TLAS instances of one drawn surface share; their id (the custom index in shaders) is its index. A mesh
	// instance has one per surface, and so has a multimesh, however many items it draws.
	// Matches RTInstance in ray_tracing_scene_inc.glsl (std430, 48 bytes).
	struct InstanceRecord {
		uint32_t vertex_offset = 0;
		uint32_t index_offset = 0;
		uint32_t flags = 0;
		uint32_t rest_vertex_offset = 0; // The undeformed mesh, which the cards show. Usually vertex_offset itself.
		uint32_t albedo[2] = {};
		uint32_t emission[2] = {};
		uint32_t card_set = RayTracingSurfaceCache::INVALID;
		uint32_t lightmap = NO_LIGHTMAP; // Bits 0-7: lightmap slot, bits 16-31: slice.
		uint32_t lightmap_uv_scale[2] = {}; // half4: offset xy, scale zw.
		// For LIGHTMAP_CAPTURE instead: lightmap_uv_scale is half4 irradiance rgb, and bits 8-31 of lightmap are
		// the direction it comes from (see pack_lightmap_capture).
	};
	static_assert(sizeof(InstanceRecord) == 48);

	// TLAS instance mask: bits 0-6 are visual layers 1-7 (layers 8-20 share bit 6), bit 7 marks shadow casters.
	// Camera and reflection rays use layers_to_mask(cull layers); shadow rays use MASK_SHADOW_CASTER.
	static constexpr uint8_t MASK_SHADOW_CASTER = 0x80;
	// Folds a lightmap capture (L2 SH) into irradiance plus one dominant direction, which fit the record.
	static void pack_lightmap_capture(const Color *p_sh, InstanceRecord &r_record);

	static uint8_t layers_to_mask(uint32_t p_layers) {
		uint32_t mask = p_layers & 0x7F;
		if (p_layers & ~0x7Fu) {
			mask |= 0x40;
		}
		return uint8_t(mask);
	}

	// The transform at the start of a multimesh item (three rows of basis and origin).
	static Transform3D multimesh_item_transform(const float *p_item);
	// Vulkan requires invertible instance transforms, and items are commonly hidden by scaling them to zero.
	static bool is_transform_traceable(const Transform3D &p_transform);
	// Whether light passes through a material, so probe rays must not stop on it: blended (a shader that casts no
	// shadows is) and clearly transparent. ProbeGIVolume leaves such materials out of its BVH.
	static bool is_see_through(bool p_shader_casts_shadows, float p_albedo_alpha) {
		return !p_shader_casts_shadows && p_albedo_alpha < 0.9f;
	}

	// A mesh instance whose BLASes no longer have the shape it is drawn with.
	struct DeformCandidate {
		RID mesh_instance;
		RID mesh;
		uint32_t triangles = 0;
		float urgency = 0.0f;
	};
	// Grows with every frame an instance waits, faster the larger it looks and if the camera sees it, so everything gets
	// its turn. p_age is in frames; an instance that was never updated comes before all others.
	static constexpr uint64_t NEVER_UPDATED = UINT64_MAX;
	static float deform_urgency(const AABB &p_bounds, const Vector3 &p_camera_position, bool p_in_view, uint64_t p_age);
	// Keeps the most urgent candidates whose triangles fit the budget. The first one always stays, whatever its size.
	static void limit_deform_candidates(LocalVector<DeformCandidate> &r_candidates, uint32_t p_triangle_budget);

	// Matches the attribute layout in ray_tracing_scene_inc.glsl (one uvec4 per vertex).
	struct VertexAttributes {
		uint32_t normal_oct = 0;
		uint32_t uv2 = 0; // half2, for lightmaps.
		float uv[2] = {};
	};
	static_assert(sizeof(VertexAttributes) == 16);

	enum DebugMode {
		DEBUG_MODE_LIT,
		DEBUG_MODE_ALBEDO,
		DEBUG_MODE_NORMAL,
		DEBUG_MODE_INSTANCE,
	};

	// Lighting shared by every ray traced pass of a frame (the RTFrame UBO).
	struct FrameLighting {
		bool has_sun = false;
		bool sun_baked = false; // Static bake mode: lightmapped hits already hold the sun.
		Vector3 sun_direction; // Towards the sun.
		Color sun_color; // Linear, energy applied.
		float sun_indirect_energy = 1.0; // Scales its bounced light. 0.0 if it is left out of global illumination.
		// For hits without baked light or probes, as the scene shader mixes them.
		Color ambient_color; // Linear, energy applied.
		RID sky_radiance; // The sky's radiance octmap, or null.
		Basis sky_orientation;
		float sky_mix = 0.0f; // Share of the ambient that comes from the sky.
		float sky_energy = 0.0f;
		float sky_border_size = 0.0f;
	};

	struct DebugParams {
		Projection projection;
		Transform3D cam_transform;
		bool orthogonal = false;
		uint32_t cull_mask = 0xFF;
		Color sky_color = Color(0.5, 0.6, 0.75);
		Color ground_color = Color(0.2, 0.18, 0.15);
		float exposure = 1.0;
		DebugMode mode = DEBUG_MODE_LIT;
	};

	// One view of the reflection pass; textures at the SSR buffer's resolution.
	struct ReflectionParams {
		Projection projection; // Depth-corrected, as SSEffects passes it to the SSR pass.
		Transform3D cam_transform;
		Vector3 eye_offset;
		bool orthogonal = false;
		uint32_t cull_mask = 0xFF;
		float max_distance = 1000.0;
		Size2i size;
		RID depth; // Raw depth (the SSR Hi-Z level 0).
		RID normal_roughness;
		RID ssr; // RGBA16F storage, read and written.
		RID mip_level; // R8 storage: roughness blur level / 14.
		uint32_t mipmaps = 1;
	};

	// One view, for the passes that trace from visible surfaces and accumulate over frames.
	struct ScreenPassParams {
		Projection projection; // As the prepass used it: with depth correction and jitter.
		Transform3D cam_transform;
		bool orthogonal = false;
		Projection prev_projection; // The previous frame's, with the jitter of this one.
		Transform3D prev_cam_transform;
		bool history_valid = false;
		uint32_t frame = 0; // Varies the noise.
		float lod_threshold = 1.0; // Mesh LOD threshold in pixels.
		Size2i size; // The render buffers' internal size.
		RID depth;
		RID normal_roughness;
	};

	// The final gather. Its own textures are half the internal size, rounded up.
	struct GatherParams : ScreenPassParams {
		RID trace; // RGBA16F storage, like the lights below.
		RID accumulated;
		RID prev_history;
		RID history;
		RID prev_guide; // RG16F storage.
		RID guide;
		RID prev_stats; // RGBA16F storage.
		RID stats;
		RID filtered;
		RID ambient; // The GI ambient buffer, which holds the probes' light and gets the result.
		bool ambient_half_size = false;
	};

	// The directional light's shadows; textures at the internal size.
	struct SunShadowParams : ScreenPassParams {
		Vector3 sun_direction; // World space, towards the sun.
		float sun_tan_radius = 0.0; // Tangent of the sun's angular radius. 0.0 is a hard shadow, which only needs the trace.
		RID trace; // RG16F storage. Its red channel is the shadow if the sun is hard.
		RID prev_history; // RGBA16F storage, these three only for a soft sun.
		RID history;
		RID filtered; // R8 storage. The shadow.
	};

	struct Stats {
		uint32_t geometries = 0;
		uint32_t deformed_geometries = 0;
		uint32_t deformed_updates = 0;
		uint32_t triangles = 0;
		uint32_t pending_blas = 0;
		uint32_t instances = 0;
		uint64_t heap_bytes = 0;
		RayTracingSurfaceCache::Stats cards;
		uint32_t lightmaps = 0;
	};

private:
	static constexpr uint32_t MIN_HEAP_VERTICES = 64 * 1024;
	static constexpr uint32_t MIN_HEAP_INDICES = 192 * 1024;
	static constexpr uint32_t MIN_INSTANCES = 256;
	// A deformed BLAS is refit this many times, then built again: refits keep the tree of the pose it was built in, and
	// its boxes overlap more the further the pose moves on.
	static constexpr uint32_t REFITS_PER_BUILD = 64;

	struct Geometry {
		uint32_t vertex_offset = RayTracingRangeAllocator::INVALID;
		uint32_t rest_vertex_offset = RayTracingRangeAllocator::INVALID; // Same as vertex_offset unless this is deformed.
		uint32_t vertex_count = 0;
		uint32_t index_offset = RayTracingRangeAllocator::INVALID;
		uint32_t index_count = 0;
		RID blas;
		bool built = false; // False while it waits in pending_blas.
		bool used = false;

		// Only if deformed.
		uint32_t updates = 0;
		uint64_t deform_version = 0; // The mesh instance's when it was last copied.
		uint64_t updated_frame = 0;

		bool is_deformed() const { return rest_vertex_offset != vertex_offset; }
	};

	struct DeformPushConstant {
		uint32_t vertex_count;
		uint32_t vertex_offset;
		uint32_t rest_vertex_offset;
		uint32_t normal_stride;
	};

	// What ray_tracing_geometry_add decoded, until the render thread uploads it.
	struct GeometryUpload {
		LocalVector<float> positions;
		LocalVector<VertexAttributes> attributes;
		LocalVector<uint32_t> indices;
	};

	struct ScenarioData {
		RID tlas;
		uint32_t tlas_capacity = 0;
		RID instance_buffer;
		uint32_t instance_capacity = 0;
		uint32_t instance_count = 0;
		uint64_t built_frame = UINT64_MAX;
		uint64_t built_geometry_version = 0;
		// Lightmap slots used by this scenario's instance records.
		RID lightmaps[MAX_LIGHTMAPS];
		uint32_t lightmap_count = 0;
	};

	// Matches RTFrame in ray_tracing_scene_inc.glsl (std140).
	struct FrameUBO {
		float sun_direction[4];
		float sun_color[4];
		float ambient_color[4]; // w: sky mix.
		float to_sky[3][4]; // Rows; w: energy, border size, the sun's indirect energy.
		struct Lightmap {
			float to_lightmap[3][4];
			float params[4];
		} lightmaps[MAX_LIGHTMAPS];
	};
	static_assert(sizeof(FrameUBO) == 96 + 64 * MAX_LIGHTMAPS);

	// Matches RTProbeVolumes in ray_tracing_scene_inc.glsl (std140).
	struct ProbeVolumesUBO {
		ProbeGI::VolumeUBO volumes[ProbeGI::MAX_VOLUMES];
		uint32_t count;
		uint32_t pad[3];
	};

	struct ReflectionUBO {
		float inv_projection[16];
		float cam_to_world[16];
		float eye_offset[4];
		int32_t size[2];
		uint32_t cull_mask;
		uint32_t orthogonal;
		float max_distance;
		float mipmaps;
		float projection_scale[2]; // Clip units per view unit at distance 1.
	};

	// Matches Params in ray_tracing_gather.glsl (std140).
	struct GatherUBO {
		float projection[16];
		float inv_projection[16];
		float cam_to_world[16];
		float view_to_prev_view[16];
		float prev_projection[16];
		int32_t size[2];
		int32_t gather_size[2];
		uint32_t frame;
		uint32_t orthogonal;
		float pixel_size;
		float lod_threshold;
		uint32_t history_valid;
		int32_t output_shift;
		uint32_t pad[2];
	};
	static_assert(sizeof(GatherUBO) == 368);

	struct GatherBlurPushConstant {
		float min_radius;
		float frames_falloff;
		float rotation;
		float pad;
	};

	enum GatherMode {
		GATHER_MODE_TRACE,
		GATHER_MODE_TEMPORAL,
		GATHER_MODE_BLUR,
		GATHER_MODE_RESOLVE,
		GATHER_MODE_MAX,
	};

	// Matches Params in ray_tracing_sun_shadows.glsl (std140).
	struct SunShadowUBO {
		float projection[16];
		float inv_projection[16];
		float cam_to_world[16];
		float view_to_prev_view[16];
		float prev_projection[16];
		float sun_direction[4];
		float sun_direction_view[4];
		int32_t size[2];
		uint32_t frame;
		uint32_t orthogonal;
		float pixel_size;
		float lod_threshold;
		uint32_t history_valid;
		uint32_t pad;
	};
	static_assert(sizeof(SunShadowUBO) == 384);

	enum SunShadowMode {
		SUN_SHADOW_MODE_TRACE,
		SUN_SHADOW_MODE_TEMPORAL,
		SUN_SHADOW_MODE_FILTER,
		SUN_SHADOW_MODE_MAX,
	};

	struct DebugUBO {
		float inv_projection[16];
		float cam_to_world[16];
		float sun_direction[4];
		float sun_color[4];
		float sky_color[4];
		float ground_color[4];
		int32_t size[2];
		uint32_t cull_mask;
		uint32_t mode;
		uint32_t orthogonal;
		uint32_t pad[3];
	};

	bool enabled = false;

	// Heaps. Positions and indices are BLAS build inputs; all three are read by shaders.
	RID position_heap;
	RID index_heap;
	RID attribute_heap;
	RayTracingRangeAllocator vertex_allocator;
	RayTracingRangeAllocator index_allocator;

	LocalVector<Geometry> geometries;
	// Resource loading threads add geometries too. The mutex guards these three; the rest is the render thread's.
	mutable Mutex geometry_upload_mutex;
	HashMap<uint32_t, GeometryUpload> geometry_uploads;
	LocalVector<uint32_t> free_geometry_ids;
	uint32_t geometry_id_count = 0;
	LocalVector<uint32_t> pending_blas;
	LocalVector<DeformCandidate> deform_candidates;
	uint32_t deformed_geometry_count = 0;
	uint32_t deformed_updates = 0; // In the last update of a scenario.
	uint32_t triangle_count = 0;
	// Bumped when a BLAS may have been freed or moved, so TLASes built earlier in the frame are rebuilt.
	uint64_t geometry_version = 0;

	HashMap<RID, ScenarioData> scenarios;
	RID current_scenario;

	// Rebuilt every frame from the visible instances.
	LocalVector<RD::AccelerationStructureInstance> tlas_instances;
	LocalVector<InstanceRecord> instance_records;
	HashMap<RID, InstanceRecord> material_cache;

	RayTracingSurfaceCache surface_cache;
	FrameLighting frame_lighting;
	RID frame_ubo;
	bool radiance_array = false;
	String shader_defines;
	ProbeGI::ActiveVolumes probe_volumes;
	RID probe_volumes_ubo;
	RID probe_lights_buffer; // ProbeGI::MAX_LIGHTS per volume.

	RayTracingDeformShaderRD deform_shader;
	RID deform_shader_version;
	PipelineDeferredRD deform_pipeline;

	RayTracingReflectionsShaderRD reflections_shader;
	RID reflections_shader_version;
	PipelineDeferredRD reflections_pipeline;
	RID reflections_ubo;

	RayTracingGatherShaderRD gather_shader;
	RID gather_shader_version;
	PipelineDeferredRD gather_pipelines[GATHER_MODE_MAX];
	RID gather_ubo;

	RayTracingSunShadowsShaderRD sun_shadows_shader;
	RID sun_shadows_shader_version;
	PipelineDeferredRD sun_shadows_pipelines[SUN_SHADOW_MODE_MAX];
	RID sun_shadows_ubo;

	RayTracingDebugShaderRD debug_shader;
	RID debug_shader_version;
	PipelineDeferredRD debug_pipeline;
	RID debug_ubo;

	void _ensure_heaps(uint32_t p_vertex_count, uint32_t p_index_count);
	void _grow_heaps(uint32_t p_vertex_capacity, uint32_t p_index_capacity);
	uint32_t _reserve_geometry_id(); // Call with geometry_upload_mutex locked.
	void _set_geometry(uint32_t p_id, const Geometry &p_geometry); // Its vertices and indices have a place in the heaps.
	void _upload_geometry(uint32_t p_geometry, const GeometryUpload &p_upload);
	bool _has_geometry(uint32_t p_geometry) const { return p_geometry < geometries.size() && geometries[p_geometry].used; }
	void _queue_blas_build(uint32_t p_geometry);
	void _build_pending_blas();
	void _find_deform_candidates(Span<RendererSceneRender::RayTracingInstance> p_instances, const Vector3 &p_camera_position);
	uint32_t _ensure_deformed_geometry(RID p_mesh_instance, RID p_mesh, uint32_t p_surface);
	void _update_deformed_geometries(Span<RendererSceneRender::RayTracingInstance> p_instances, const Vector3 &p_camera_position);
	void _free_scenario(ScenarioData &p_data);
	static uint8_t _instance_mask(const RendererSceneRender::RayTracingInstance &p_instance);
	void _add_instance(ScenarioData &p_data, const RendererSceneRender::RayTracingInstance &p_instance, bool p_multimesh);
	void _material_record(RID p_material, InstanceRecord &r_record);
	uint32_t _lightmap_slot(ScenarioData &p_data, RID p_lightmap_instance);
	void _update_frame_ubo(const ScenarioData &p_data);

public:
	static bool is_supported();

	bool is_enabled() const { return enabled; }

	// p_capturer draws meshes for the surface cache (the scene renderer).
	// p_roughness_layers and p_radiance_array describe the sky's radiance octmaps.
	void init(RayTracingSurfaceCache::Capturer *p_capturer, int p_roughness_layers, bool p_radiance_array);
	void free();

	// MeshStorage::RayTracingGeometryListener
	virtual uint32_t ray_tracing_geometry_add(const RenderingServerTypes::SurfaceData &p_surface) override;
	virtual void ray_tracing_geometry_free(uint32_t p_geometry) override;
	virtual void ray_tracing_geometry_update_positions(uint32_t p_geometry, uint32_t p_offset, Span<uint8_t> p_data) override;

	// Uploads the geometries added since the last frame. Call once per frame, before any scenario is updated.
	void upload_geometries();

	// Updates deformed geometry, builds pending BLASes and this scenario's TLAS (once per frame per scenario) and makes
	// it current. Call after the skinning of what is drawn this frame.
	void update_scenario(RID p_scenario, Span<RendererSceneRender::RayTracingInstance> p_instances, const Vector3 &p_camera_position);
	void scenario_free(RID p_scenario);
	bool has_current_tlas() const;

	// Lighting for this frame's ray traced passes. Call before tracing.
	void set_frame_lighting(const FrameLighting &p_lighting);

	// Probe GI volumes that light this view's hits. Call once the probes are relit, for every view (the textures may
	// be gone by the next).
	void set_probe_volumes(const ProbeGI::ActiveVolumes &p_volumes);

	// The uniforms of ray_tracing_scene_inc.glsl for the current scenario: bindings 0 to 20, or 0 to 13 without probe
	// volumes (RT_NO_PROBE_VOLUMES).
	Vector<RD::Uniform> get_scene_uniforms(bool p_probe_volumes = true) const;
	// What a shader that includes ray_tracing_scene_inc.glsl must be compiled with.
	const String &get_shader_defines() const { return shader_defines; }

	// Traces the debug view into p_output (RGBA16F storage, display-referred sRGB).
	void draw_debug(RID p_output, const Size2i &p_size, const DebugParams &p_params);

	// Traces reflections for the pixels SSR left uncovered and blends them into the SSR buffer (one view).
	void trace_reflections(const ReflectionParams &p_params);

	// Traces the sun's shadow for every pixel of the prepass and, if the sun is soft, denoises it.
	void trace_sun_shadows(const SunShadowParams &p_params);

	// Whether this view's scenario has probe volumes, which the final gather reads.
	bool has_probe_volumes() const { return probe_volumes.count > 0; }
	// Replaces the probes' light in the GI ambient buffer with light gathered per pixel.
	void trace_gather(const GatherParams &p_params);

	Stats get_stats() const;
};

} // namespace RendererRD
