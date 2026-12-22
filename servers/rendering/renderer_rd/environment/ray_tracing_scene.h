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

#include "core/templates/hash_map.h"
#include "core/templates/local_vector.h"
#include "core/templates/span.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_range_allocator.h"
#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_debug.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/renderer_scene_render.h"
#include "servers/rendering/rendering_device.h"

namespace RendererRD {

// Hardware ray tracing scene (R7): every triangle mesh surface gets a BLAS when it is created, and each scenario
// gets a TLAS rebuilt every frame from its visible mesh instances. Ray traced passes (the debug view now; reflections,
// shadows and GI next) bind the TLAS together with the geometry heaps through ray_tracing_scene_inc.glsl.
//
// Geometry lives in three shared GPU heaps (positions, indices, shading attributes) carved up by
// RayTracingRangeAllocator, so a shader can read any hit triangle without bindless buffers. Each BLAS is built
// straight from its range of the position and index heaps.
//
// Needs RenderingDevice::SUPPORTS_RAY_QUERY and the project setting rendering/ray_tracing/enabled.
class RayTracingScene : public MeshStorage::RayTracingGeometryListener {
public:
	// Matches RTInstance in ray_tracing_scene_inc.glsl (std430, 32 bytes).
	struct InstanceRecord {
		uint32_t vertex_offset = 0;
		uint32_t index_offset = 0;
		uint32_t flags = 0;
		uint32_t layer_mask = 0;
		uint32_t albedo[2] = {};
		uint32_t emission[2] = {};
	};
	static_assert(sizeof(InstanceRecord) == 32);

	// TLAS instance mask: bits 0-6 are visual layers 1-7 (layers 8-20 share bit 6), bit 7 marks shadow casters.
	// Camera and reflection rays use layers_to_mask(cull layers); shadow rays use MASK_SHADOW_CASTER.
	static constexpr uint8_t MASK_SHADOW_CASTER = 0x80;
	static uint8_t layers_to_mask(uint32_t p_layers) {
		uint32_t mask = p_layers & 0x7F;
		if (p_layers & ~0x7Fu) {
			mask |= 0x40;
		}
		return uint8_t(mask);
	}

	// Matches the attribute layout in ray_tracing_scene_inc.glsl (one uvec4 per vertex).
	struct VertexAttributes {
		uint32_t normal_oct = 0;
		uint32_t reserved = 0;
		float uv[2] = {};
	};
	static_assert(sizeof(VertexAttributes) == 16);

	enum DebugMode {
		DEBUG_MODE_LIT,
		DEBUG_MODE_ALBEDO,
		DEBUG_MODE_NORMAL,
		DEBUG_MODE_INSTANCE,
	};

	struct DebugParams {
		Projection projection;
		Transform3D cam_transform;
		bool orthogonal = false;
		uint32_t cull_mask = 0xFF;
		bool has_sun = false;
		Vector3 sun_direction; // Towards the sun.
		Color sun_color; // Linear, energy applied.
		Color sky_color = Color(0.5, 0.6, 0.75);
		Color ground_color = Color(0.2, 0.18, 0.15);
		float exposure = 1.0;
		DebugMode mode = DEBUG_MODE_LIT;
	};

	struct Stats {
		uint32_t geometries = 0;
		uint32_t triangles = 0;
		uint32_t pending_blas = 0;
		uint32_t instances = 0;
		uint64_t heap_bytes = 0;
	};

private:
	static constexpr uint32_t MIN_HEAP_VERTICES = 64 * 1024;
	static constexpr uint32_t MIN_HEAP_INDICES = 192 * 1024;
	static constexpr uint32_t MIN_INSTANCES = 256;

	struct Geometry {
		uint32_t vertex_offset = RayTracingRangeAllocator::INVALID;
		uint32_t vertex_count = 0;
		uint32_t index_offset = RayTracingRangeAllocator::INVALID;
		uint32_t index_count = 0;
		RID blas;
		bool built = false;
		bool used = false;
	};

	struct ScenarioData {
		RID tlas;
		uint32_t tlas_capacity = 0;
		RID instance_buffer;
		uint32_t instance_capacity = 0;
		uint32_t instance_count = 0;
		uint64_t built_frame = UINT64_MAX;
		uint64_t built_geometry_version = 0;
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
	LocalVector<uint32_t> free_geometry_ids;
	LocalVector<uint32_t> pending_blas;
	uint32_t triangle_count = 0;
	// Bumped when a BLAS may have been freed or moved, so TLASes built earlier in the frame are rebuilt.
	uint64_t geometry_version = 0;

	HashMap<RID, ScenarioData> scenarios;
	RID current_scenario;

	// Rebuilt every frame from the visible instances.
	LocalVector<RD::AccelerationStructureInstance> tlas_instances;
	LocalVector<InstanceRecord> instance_records;
	HashMap<RID, InstanceRecord> material_cache;

	RayTracingDebugShaderRD debug_shader;
	RID debug_shader_version;
	PipelineDeferredRD debug_pipeline;
	RID debug_ubo;

	void _ensure_heaps(uint32_t p_vertex_count, uint32_t p_index_count);
	void _grow_heaps(uint32_t p_vertex_capacity, uint32_t p_index_capacity);
	void _build_pending_blas();
	void _free_scenario(ScenarioData &p_data);
	void _material_record(RID p_material, InstanceRecord &r_record);

public:
	static bool is_supported();

	bool is_enabled() const { return enabled; }

	void init();
	void free();

	// MeshStorage::RayTracingGeometryListener
	virtual uint32_t ray_tracing_geometry_add(const RenderingServerTypes::SurfaceData &p_surface) override;
	virtual void ray_tracing_geometry_free(uint32_t p_geometry) override;

	// Builds pending BLASes and this scenario's TLAS (once per frame per scenario) and makes it current.
	void update_scenario(RID p_scenario, Span<RendererSceneRender::RayTracingInstance> p_instances);
	void scenario_free(RID p_scenario);
	bool has_current_tlas() const;

	// The uniforms of ray_tracing_scene_inc.glsl for the current scenario (bindings 0 to 4).
	Vector<RD::Uniform> get_scene_uniforms() const;

	// Traces the debug view into p_output (RGBA16F storage, display-referred sRGB).
	void draw_debug(RID p_output, const Size2i &p_size, const DebugParams &p_params);

	Stats get_stats() const;
};

} // namespace RendererRD
