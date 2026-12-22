/**************************************************************************/
/*  ray_tracing_scene.cpp                                                 */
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

#include "ray_tracing_scene.h"

#include "core/config/project_settings.h"
#include "core/math/math_funcs_binary.h"
#include "servers/rendering/renderer_geometry_instance.h"
#include "servers/rendering/renderer_rd/storage_rd/light_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"
#include "servers/rendering/rendering_server.h"
#include "servers/rendering/rendering_server_globals.h"

using namespace RendererRD;

static uint32_t _pack_half2(float p_a, float p_b) {
	return uint32_t(Math::make_half_float(p_a)) | (uint32_t(Math::make_half_float(p_b)) << 16);
}

static uint32_t _pack_snorm16x2(float p_a, float p_b) {
	const int32_t a = int32_t(Math::round(CLAMP(p_a, -1.0f, 1.0f) * 32767.0f));
	const int32_t b = int32_t(Math::round(CLAMP(p_b, -1.0f, 1.0f) * 32767.0f));
	return (uint32_t(a) & 0xFFFF) | ((uint32_t(b) & 0xFFFF) << 16);
}

bool RayTracingScene::is_supported() {
	RenderingDevice *rd = RD::get_singleton();
	return rd != nullptr && rd->has_feature(RD::SUPPORTS_RAY_QUERY) && rd->has_feature(RD::SUPPORTS_BUFFER_DEVICE_ADDRESS);
}

void RayTracingScene::init(RayTracingSurfaceCache::Capturer *p_capturer, int p_roughness_layers, bool p_radiance_array) {
	if (!GLOBAL_GET("rendering/ray_tracing/enabled")) {
		return;
	}
	if (!is_supported()) {
		print_line("Ray tracing: enabled in the project, but this GPU or driver has no ray query support. Ray traced passes are off.");
		return;
	}
	enabled = true;

	Vector<String> modes;
	modes.push_back("\n");
	radiance_array = p_radiance_array;
	shader_defines = "\n#define RT_MAX_ROUGHNESS_LOD " + itos(p_roughness_layers - 1) + ".0\n";
	if (radiance_array) {
		shader_defines += "\n#define USE_RADIANCE_OCTMAP_ARRAY\n";
	}
	debug_shader.initialize(modes, shader_defines);
	debug_shader_version = debug_shader.version_create();
	debug_pipeline.create_compute_pipeline(debug_shader.version_get_shader(debug_shader_version, 0));
	debug_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(DebugUBO));

	reflections_shader.initialize(modes, shader_defines);
	reflections_shader_version = reflections_shader.version_create();
	reflections_pipeline.create_compute_pipeline(reflections_shader.version_get_shader(reflections_shader_version, 0));
	reflections_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(ReflectionUBO));

	deform_shader.initialize(modes);
	deform_shader_version = deform_shader.version_create();
	deform_pipeline.create_compute_pipeline(deform_shader.version_get_shader(deform_shader_version, 0));

	Vector<String> gather_modes;
	gather_modes.push_back("\n#define MODE_TRACE\n");
	gather_modes.push_back("\n#define MODE_TEMPORAL\n");
	gather_modes.push_back("\n#define MODE_BLUR\n");
	gather_modes.push_back("\n#define MODE_RESOLVE\n");
	gather_shader.initialize(gather_modes, shader_defines);
	gather_shader_version = gather_shader.version_create();
	for (int i = 0; i < GATHER_MODE_MAX; i++) {
		gather_pipelines[i].create_compute_pipeline(gather_shader.version_get_shader(gather_shader_version, i));
	}
	gather_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(GatherUBO));

	Vector<String> sun_shadow_modes;
	sun_shadow_modes.push_back("\n#define MODE_TRACE\n");
	sun_shadow_modes.push_back("\n#define MODE_TEMPORAL\n");
	sun_shadow_modes.push_back("\n#define MODE_FILTER\n");
	sun_shadows_shader.initialize(sun_shadow_modes, shader_defines);
	sun_shadows_shader_version = sun_shadows_shader.version_create();
	for (int i = 0; i < SUN_SHADOW_MODE_MAX; i++) {
		sun_shadows_pipelines[i].create_compute_pipeline(sun_shadows_shader.version_get_shader(sun_shadows_shader_version, i));
	}
	sun_shadows_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(SunShadowUBO));

	frame_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(FrameUBO));
	const ProbeVolumesUBO no_volumes = {};
	probe_volumes_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(ProbeVolumesUBO), Span<uint8_t>((const uint8_t *)&no_volumes, sizeof(ProbeVolumesUBO)));
	probe_lights_buffer = RD::get_singleton()->storage_buffer_create(ProbeGI::MAX_VOLUMES * ProbeGI::MAX_LIGHTS * ProbeGI::LIGHT_FLOATS * sizeof(float));
	surface_cache.init(p_capturer);

	_grow_heaps({ RayTracingGeometryTable::MIN_VERTICES, RayTracingGeometryTable::MIN_INDICES });

	MeshStorage::get_singleton()->set_ray_tracing_geometry_listener(this);
	print_verbose("Ray tracing: ray query scene enabled.");
}

void RayTracingScene::free() {
	if (!enabled) {
		return;
	}
	MeshStorage::get_singleton()->set_ray_tracing_geometry_listener(nullptr);

	for (KeyValue<RID, ScenarioData> &E : scenarios) {
		_free_scenario(E.value);
	}
	scenarios.clear();

	RenderingDevice *rd = RD::get_singleton();
	for (uint32_t i = 0; i < geometries.size(); i++) {
		if (geometries[i].blas.is_valid()) {
			rd->free_rid(geometries[i].blas);
		}
	}
	geometries.clear();
	geometry_uploads.clear();
	_free_retired_heaps();

	for (RID *heap : { &position_heap, &index_heap, &attribute_heap }) {
		if (heap->is_valid()) {
			rd->free_rid(*heap);
			*heap = RID();
		}
	}

	surface_cache.free();

	debug_pipeline.free();
	deform_pipeline.free();
	reflections_pipeline.free();
	for (PipelineDeferredRD &pipeline : gather_pipelines) {
		pipeline.free();
	}
	for (PipelineDeferredRD &pipeline : sun_shadows_pipelines) {
		pipeline.free();
	}
	for (RID *ubo : { &debug_ubo, &reflections_ubo, &gather_ubo, &sun_shadows_ubo, &frame_ubo, &probe_volumes_ubo, &probe_lights_buffer }) {
		if (ubo->is_valid()) {
			rd->free_rid(*ubo);
			*ubo = RID();
		}
	}
	if (debug_shader_version.is_valid()) {
		debug_shader.version_free(debug_shader_version);
	}
	if (deform_shader_version.is_valid()) {
		deform_shader.version_free(deform_shader_version);
	}
	if (reflections_shader_version.is_valid()) {
		reflections_shader.version_free(reflections_shader_version);
	}
	if (gather_shader_version.is_valid()) {
		gather_shader.version_free(gather_shader_version);
		gather_shader_version = RID();
	}
	if (sun_shadows_shader_version.is_valid()) {
		sun_shadows_shader.version_free(sun_shadows_shader_version);
	}
	enabled = false;
}

/* GEOMETRY */

uint64_t RayTracingScene::_heap_bytes(const RayTracingGeometryTable::Capacity &p_capacity) {
	return uint64_t(p_capacity.vertices) * (sizeof(float) * 3 + sizeof(VertexAttributes)) + uint64_t(p_capacity.indices) * sizeof(uint32_t);
}

static constexpr BitField<RD::BufferCreationBits> BLAS_INPUT_BITS = RD::BUFFER_CREATION_AS_STORAGE_BIT | RD::BUFFER_CREATION_DEVICE_ADDRESS_BIT | RD::BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT;

bool RayTracingScene::_create_vertex_heaps(uint32_t p_capacity, RID &r_positions, RID &r_attributes) {
	RenderingDevice *rd = RD::get_singleton();
	r_positions = rd->vertex_buffer_create(p_capacity * sizeof(float) * 3, {}, BLAS_INPUT_BITS);
	ERR_FAIL_COND_V(r_positions.is_null(), false);
	r_attributes = rd->storage_buffer_create(p_capacity * sizeof(VertexAttributes));
	if (r_attributes.is_null()) {
		rd->free_rid(r_positions);
		ERR_FAIL_V(false);
	}
	return true;
}

RID RayTracingScene::_create_index_heap(uint32_t p_capacity) {
	return RD::get_singleton()->index_buffer_create(p_capacity, RD::INDEX_BUFFER_FORMAT_UINT32, {}, false, BLAS_INPUT_BITS);
}

void RayTracingScene::_grow_heaps(const RayTracingGeometryTable::Capacity &p_capacity) {
	RenderingDevice *rd = RD::get_singleton();
	const RayTracingGeometryTable::Capacity old = geometries.get_capacity();
	const bool vertices_grow = p_capacity.vertices > old.vertices;
	const bool indices_grow = p_capacity.indices > old.indices;
	if (!vertices_grow && !indices_grow) {
		return;
	}

	RID positions;
	RID attributes;
	RID indices;
	if (vertices_grow && !_create_vertex_heaps(p_capacity.vertices, positions, attributes)) {
		return;
	}
	if (indices_grow) {
		indices = _create_index_heap(p_capacity.indices);
		if (indices.is_null()) {
			if (vertices_grow) {
				rd->free_rid(positions);
				rd->free_rid(attributes);
			}
			ERR_FAIL();
		}
	}

	// RenderingDevice frees a BLAS along with its build inputs, so replaced heaps mean every BLAS is built again.
	for (uint32_t i = 0; i < geometries.size(); i++) {
		Geometry &g = geometries[i];
		if (g.blas.is_valid()) {
			rd->free_rid(g.blas);
			g.blas = RID();
		}
	}
	_free_retired_heaps();
	geometries.grow(p_capacity);

	if (vertices_grow) {
		if (position_heap.is_valid()) {
			rd->buffer_copy(position_heap, positions, 0, 0, old.vertices * sizeof(float) * 3);
			rd->buffer_copy(attribute_heap, attributes, 0, 0, old.vertices * sizeof(VertexAttributes));
			rd->free_rid(position_heap);
			rd->free_rid(attribute_heap);
		}
		position_heap = positions;
		attribute_heap = attributes;
	}
	if (indices_grow) {
		if (index_heap.is_valid()) {
			rd->buffer_copy(index_heap, indices, 0, 0, old.indices * sizeof(uint32_t));
			rd->free_rid(index_heap);
		}
		index_heap = indices;
	}
}

// Moves the geometry into smaller heaps. Shaders read the new ones at once, through the offsets of this frame's instance
// records. The BLASes stay as they are: a built BLAS does not read its inputs again, and holds the same triangles
// wherever those are. But RenderingDevice ties it to the buffers it was built from, so these are only retired here, and
// freed once _maintain_heaps() has replaced the BLASes a few at a time. Everything freed outlives the frames in flight.
void RayTracingScene::_shrink_heaps(const RayTracingGeometryTable::Capacity &p_capacity) {
	RenderingDevice *rd = RD::get_singleton();
	const RayTracingGeometryTable::Capacity old = geometries.get_capacity();
	const bool vertices_shrink = p_capacity.vertices < old.vertices;
	const bool indices_shrink = p_capacity.indices < old.indices;

	RID positions;
	RID attributes;
	RID indices;
	if (vertices_shrink && !_create_vertex_heaps(p_capacity.vertices, positions, attributes)) {
		return;
	}
	if (indices_shrink) {
		indices = _create_index_heap(p_capacity.indices);
		if (indices.is_null()) {
			if (vertices_shrink) {
				rd->free_rid(positions);
				rd->free_rid(attributes);
			}
			ERR_FAIL();
		}
	}

	LocalVector<RayTracingGeometryTable::Move> vertex_moves;
	LocalVector<RayTracingGeometryTable::Move> index_moves;
	geometries.shrink(p_capacity, vertex_moves, index_moves);

	const auto copy = [rd](RID p_from, RID p_to, const LocalVector<RayTracingGeometryTable::Move> &p_moves, uint32_t p_stride) {
		for (const RayTracingGeometryTable::Move &move : p_moves) {
			rd->buffer_copy(p_from, p_to, move.from * p_stride, move.to * p_stride, move.size * p_stride);
		}
	};
	if (vertices_shrink) {
		copy(position_heap, positions, vertex_moves, sizeof(float) * 3);
		copy(attribute_heap, attributes, vertex_moves, sizeof(VertexAttributes));
		rd->free_rid(attribute_heap);
		retired_position_heap = position_heap;
		retired_bytes += uint64_t(old.vertices) * sizeof(float) * 3;
		position_heap = positions;
		attribute_heap = attributes;
	}
	if (indices_shrink) {
		copy(index_heap, indices, index_moves, sizeof(uint32_t));
		retired_index_heap = index_heap;
		retired_bytes += uint64_t(old.indices) * sizeof(uint32_t);
		index_heap = indices;
	}
	print_verbose(vformat("Ray tracing: geometry heaps shrank from %d to %d KiB.", _heap_bytes(old) / 1024, _heap_bytes(p_capacity) / 1024));
}

void RayTracingScene::_free_retired_heaps() {
	for (RID *heap : { &retired_position_heap, &retired_index_heap }) {
		if (heap->is_valid()) {
			RD::get_singleton()->free_rid(*heap);
			*heap = RID();
		}
	}
	retired_bytes = 0;
}

void RayTracingScene::_maintain_heaps() {
	if (retired_bytes == 0) {
		const RayTracingGeometryTable::Capacity capacity = geometries.update_shrinking();
		if (capacity == geometries.get_capacity()) {
			return;
		}
		_shrink_heaps(capacity);
	}
	geometries.queue_outdated(OUTDATED_TRIANGLES_PER_FRAME);
	_build_pending_blas();
	if (!geometries.has_outdated()) {
		_free_retired_heaps();
	}
}

uint32_t RayTracingScene::ray_tracing_geometry_add(const RenderingServerTypes::SurfaceData &p_surface) {
	ERR_FAIL_COND_V(!enabled, INVALID_GEOMETRY);

	// Decode the surface's packed (possibly compressed) vertex streams once, on the CPU.
	Array arrays = RenderingServer::get_singleton()->mesh_create_arrays_from_surface_data(p_surface);
	if (arrays.size() != RSE::ARRAY_MAX) {
		return INVALID_GEOMETRY;
	}
	const PackedVector3Array vertices = arrays[RSE::ARRAY_VERTEX];
	const PackedVector3Array normals = arrays[RSE::ARRAY_NORMAL];
	const PackedVector2Array uvs = arrays[RSE::ARRAY_TEX_UV];
	const PackedVector2Array uv2s = arrays[RSE::ARRAY_TEX_UV2];
	PackedInt32Array indices = arrays[RSE::ARRAY_INDEX];

	const uint32_t vertex_count = vertices.size();
	if (vertex_count == 0) {
		return INVALID_GEOMETRY;
	}
	if (indices.is_empty()) {
		indices.resize(vertex_count - vertex_count % 3);
		int32_t *w = indices.ptrw();
		for (int32_t i = 0; i < indices.size(); i++) {
			w[i] = i;
		}
	}
	uint32_t index_count = indices.size() - indices.size() % 3;
	// Surfaces with a rewritable index buffer (virtual geometry) are created with
	// room to spare: leave the empty triangles at the end out of the BLAS.
	const int32_t *index_ptr = indices.ptr();
	while (index_count >= 3 && index_ptr[index_count - 1] == index_ptr[index_count - 2] && index_ptr[index_count - 1] == index_ptr[index_count - 3]) {
		index_count -= 3;
	}
	if (index_count == 0) {
		return INVALID_GEOMETRY;
	}

	GeometryUpload upload;
	LocalVector<float> &positions = upload.positions;
	positions.resize(vertex_count * 3);
	LocalVector<VertexAttributes> &attributes = upload.attributes;
	attributes.resize(vertex_count);
	const bool has_normals = normals.size() == int(vertex_count);
	const bool has_uvs = uvs.size() == int(vertex_count);
	const bool has_uv2s = uv2s.size() == int(vertex_count);
	for (uint32_t i = 0; i < vertex_count; i++) {
		const Vector3 &v = vertices[i];
		positions[i * 3 + 0] = v.x;
		positions[i * 3 + 1] = v.y;
		positions[i * 3 + 2] = v.z;

		VertexAttributes &a = attributes[i];
		if (has_normals && !normals[i].is_zero_approx()) {
			const Vector2 oct = normals[i].normalized().octahedron_encode() * 2.0f - Vector2(1.0f, 1.0f);
			a.normal_oct = _pack_snorm16x2(oct.x, oct.y);
		} else {
			a.normal_oct = 0; // Decodes to +Z; the shader falls back to the geometric normal when it disagrees.
		}
		a.uv[0] = has_uvs ? uvs[i].x : 0.0f;
		a.uv[1] = has_uvs ? uvs[i].y : 0.0f;
		a.uv2 = has_uv2s ? _pack_half2(uv2s[i].x, uv2s[i].y) : 0;
	}

	LocalVector<uint32_t> &local_indices = upload.indices;
	local_indices.resize(index_count);
	for (uint32_t i = 0; i < index_count; i++) {
		const int32_t index = indices[i];
		local_indices[i] = (index >= 0 && uint32_t(index) < vertex_count) ? uint32_t(index) : 0;
	}

	const uint32_t id = geometries.reserve_id();
	MutexLock lock(geometry_upload_mutex);
	geometry_uploads.insert(id, GeometryUpload())->value = std::move(upload);
	return id;
}

void RayTracingScene::upload_geometries() {
	HashMap<uint32_t, GeometryUpload> uploads;
	{
		MutexLock lock(geometry_upload_mutex);
		if (geometry_uploads.is_empty()) {
			return;
		}
		uploads = std::move(geometry_uploads);
	}
	for (const KeyValue<uint32_t, GeometryUpload> &E : uploads) {
		_upload_geometry(E.key, E.value);
	}
	geometry_version++;
}

void RayTracingScene::_upload_geometry(uint32_t p_geometry, const GeometryUpload &p_upload) {
	const uint32_t vertex_count = p_upload.attributes.size();
	const uint32_t index_count = p_upload.indices.size();
	_grow_heaps(geometries.get_capacity_for(vertex_count, index_count));
	ERR_FAIL_COND_MSG(!geometries.add(p_geometry, vertex_count, index_count), "Ray tracing: no room for a mesh surface. It is not traced.");

	const Geometry &g = geometries[p_geometry];
	RenderingDevice *rd = RD::get_singleton();
	rd->buffer_update(position_heap, g.vertex_offset * sizeof(float) * 3, vertex_count * sizeof(float) * 3, p_upload.positions.ptr());
	rd->buffer_update(attribute_heap, g.vertex_offset * sizeof(VertexAttributes), vertex_count * sizeof(VertexAttributes), p_upload.attributes.ptr());
	rd->buffer_update(index_heap, g.index_offset * sizeof(uint32_t), index_count * sizeof(uint32_t), p_upload.indices.ptr());
}

void RayTracingScene::ray_tracing_geometry_free(uint32_t p_geometry) {
	{
		MutexLock lock(geometry_upload_mutex);
		if (geometry_uploads.erase(p_geometry)) {
			geometries.release_id(p_geometry);
			return;
		}
	}
	ERR_FAIL_UNSIGNED_INDEX(p_geometry, geometries.size());
	Geometry &g = geometries[p_geometry];
	ERR_FAIL_COND(!g.used);

	if (g.blas.is_valid()) {
		RD::get_singleton()->free_rid(g.blas);
	}
	geometries.remove(p_geometry);
	geometry_version++;
}

void RayTracingScene::ray_tracing_geometry_update_positions(uint32_t p_geometry, uint32_t p_offset, Span<uint8_t> p_data) {
	{
		MutexLock lock(geometry_upload_mutex);
		GeometryUpload *upload = geometry_uploads.getptr(p_geometry);
		if (upload) {
			const uint32_t positions_size = upload->positions.size() * sizeof(float);
			if (p_offset < positions_size) {
				memcpy((uint8_t *)upload->positions.ptr() + p_offset, p_data.ptr(), MIN(uint32_t(p_data.size()), positions_size - p_offset));
			}
			return;
		}
	}
	ERR_FAIL_UNSIGNED_INDEX(p_geometry, geometries.size());
	Geometry &g = geometries[p_geometry];
	ERR_FAIL_COND(!g.used);

	// Normals and tangents follow the positions in the same buffer. The traced normals keep their first values: they
	// are interleaved with UVs this update does not carry.
	const uint32_t positions_size = g.vertex_count * sizeof(float) * 3;
	if (p_offset >= positions_size) {
		return;
	}
	const uint32_t size = MIN(uint32_t(p_data.size()), positions_size - p_offset);
	RD::get_singleton()->buffer_update(position_heap, g.vertex_offset * sizeof(float) * 3 + p_offset, size, p_data.ptr());
	geometries.queue_build(p_geometry);
	geometry_version++;
}

void RayTracingScene::_build_pending_blas() {
	if (geometries.get_build_queue().is_empty()) {
		return;
	}
	RenderingDevice *rd = RD::get_singleton();
	RD::get_singleton()->draw_command_begin_label("Ray Tracing BLAS Build");

	for (uint32_t id : geometries.get_build_queue()) {
		Geometry &g = geometries[id];
		if (g.blas_outdated) {
			rd->free_rid(g.blas);
			g.blas = RID();
			g.blas_outdated = false;
		}

		// A geometry whose positions changed keeps its BLAS and is built again in place.
		if (g.blas.is_null()) {
			RD::AccelerationStructureGeometry geometry;
			// Opaque unless the instance says otherwise (materials with an alpha mask).
			geometry.flags = RD::ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT;
			geometry.vertex_buffer = position_heap;
			geometry.vertex_offset = g.vertex_offset * sizeof(float) * 3;
			geometry.vertex_stride = sizeof(float) * 3;
			geometry.vertex_count = g.vertex_count;
			geometry.vertex_format = RD::DATA_FORMAT_R32G32B32_SFLOAT;
			geometry.index_buffer = index_heap;
			geometry.index_offset = g.index_offset * sizeof(uint32_t);
			geometry.index_count = g.index_count;

			BitField<RD::AccelerationStructureFlagBits> flags = RD::ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT;
			if (g.is_deformed()) {
				flags.set_flag(RD::ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT);
			}
			g.blas = rd->blas_create(Span<RD::AccelerationStructureGeometry>(&geometry, 1), flags);
			ERR_CONTINUE(g.blas.is_null());
		}
		const Error err = rd->blas_build(g.blas);
		ERR_CONTINUE(err != OK);
		g.built = true;
	}
	geometries.clear_build_queue();

	RD::get_singleton()->draw_command_end_label();
}

/* DEFORMED GEOMETRY */

float RayTracingScene::deform_urgency(const AABB &p_bounds, const Vector3 &p_camera_position, bool p_in_view, uint64_t p_age) {
	if (p_age == NEVER_UPDATED) {
		return float(Math::INF);
	}
	const float distance = p_bounds.get_support(p_camera_position - p_bounds.get_center()).distance_to(p_camera_position);
	// Never zero, or the instance would wait forever.
	const float apparent_size = CLAMP(p_bounds.size.length() / MAX(distance, 0.01f), 1.0f / 64.0f, 1.0f);
	return apparent_size * (p_in_view ? 1.0f : 0.25f) * float(p_age);
}

void RayTracingScene::limit_deform_candidates(LocalVector<DeformCandidate> &r_candidates, uint32_t p_triangle_budget) {
	struct MostUrgentFirst {
		bool operator()(const DeformCandidate &p_a, const DeformCandidate &p_b) const { return p_a.urgency > p_b.urgency; }
	};
	r_candidates.sort_custom<MostUrgentFirst>();

	uint32_t kept = 0;
	uint64_t triangles = 0;
	for (const DeformCandidate &candidate : r_candidates) {
		if (kept == 0 || triangles + candidate.triangles <= p_triangle_budget) {
			triangles += candidate.triangles;
			r_candidates[kept++] = candidate;
		}
	}
	r_candidates.resize(kept);
}

void RayTracingScene::_find_deform_candidates(Span<RendererSceneRender::RayTracingInstance> p_instances, const Vector3 &p_camera_position) {
	MeshStorage *mesh_storage = MeshStorage::get_singleton();
	const uint64_t frame = RSG::rasterizer->get_frame_number();
	deform_candidates.clear();
	for (const RendererSceneRender::RayTracingInstance &instance : p_instances) {
		const RenderGeometryInstanceBase *geometry = static_cast<const RenderGeometryInstanceBase *>(instance.geometry);
		if (geometry->mesh_instance.is_null() || _instance_mask(instance) == 0) {
			continue;
		}

		DeformCandidate candidate;
		candidate.mesh_instance = geometry->mesh_instance;
		candidate.mesh = geometry->data->base;
		bool outdated = mesh_storage->mesh_instance_needs_update(candidate.mesh_instance);
		const uint64_t deform_version = mesh_storage->mesh_instance_get_deform_version(candidate.mesh_instance);
		uint64_t age = 0;
		const uint32_t surface_count = mesh_storage->mesh_get_surface_count(candidate.mesh);
		for (uint32_t i = 0; i < surface_count; i++) {
			const uint32_t rest = mesh_storage->mesh_surface_get_ray_tracing_geometry(mesh_storage->mesh_get_surface(candidate.mesh, i));
			if (!geometries.has(rest) || mesh_storage->mesh_instance_surface_get_deformed_buffer(candidate.mesh_instance, i).is_null()) {
				continue;
			}
			candidate.triangles += geometries[rest].index_count / 3;
			const uint32_t id = mesh_storage->mesh_instance_surface_get_ray_tracing_geometry(candidate.mesh_instance, i);
			if (geometries.has(id)) {
				outdated = outdated || geometries[id].deform_version != deform_version;
				age = MAX(age, frame - geometries[id].updated_frame);
			} else {
				outdated = true;
				age = NEVER_UPDATED;
			}
		}
		if (outdated && candidate.triangles > 0) {
			candidate.urgency = deform_urgency(geometry->transformed_aabb, p_camera_position, instance.in_view, age);
			deform_candidates.push_back(candidate);
		}
	}
}

uint32_t RayTracingScene::_ensure_deformed_geometry(RID p_mesh_instance, RID p_mesh, uint32_t p_surface) {
	MeshStorage *mesh_storage = MeshStorage::get_singleton();
	const uint32_t existing = mesh_storage->mesh_instance_surface_get_ray_tracing_geometry(p_mesh_instance, p_surface);
	if (geometries.has(existing)) {
		return existing;
	}
	const uint32_t rest = mesh_storage->mesh_surface_get_ray_tracing_geometry(mesh_storage->mesh_get_surface(p_mesh, p_surface));
	if (!geometries.has(rest) || geometries[rest].vertex_count == 0) {
		return INVALID_GEOMETRY; // Not uploaded yet, or there was no room for it.
	}

	_grow_heaps(geometries.get_capacity_for(geometries[rest].vertex_count, 0));
	const uint32_t id = geometries.add_deformed(rest);
	ERR_FAIL_COND_V(id == RayTracingGeometryTable::INVALID, INVALID_GEOMETRY);
	geometry_version++;
	mesh_storage->mesh_instance_surface_set_ray_tracing_geometry(p_mesh_instance, p_surface, id);
	return id;
}

void RayTracingScene::_update_deformed_geometries(Span<RendererSceneRender::RayTracingInstance> p_instances, const Vector3 &p_camera_position) {
	deformed_updates = 0;
	_find_deform_candidates(p_instances, p_camera_position);
	if (deform_candidates.is_empty()) {
		return;
	}
	limit_deform_candidates(deform_candidates, GLOBAL_GET_CACHED(uint32_t, "rendering/ray_tracing/deformed_triangles_per_frame"));

	// Culling only skins what this frame draws, but rays also reach what is behind the camera.
	MeshStorage *mesh_storage = MeshStorage::get_singleton();
	for (const DeformCandidate &candidate : deform_candidates) {
		mesh_storage->mesh_instance_check_for_update(candidate.mesh_instance);
	}
	mesh_storage->update_mesh_instances();

	struct Copy {
		uint32_t geometry = 0;
		RID source;
		uint32_t normal_stride = 0;
	};
	thread_local LocalVector<Copy> copies;
	copies.clear();
	const uint64_t frame = RSG::rasterizer->get_frame_number();
	for (const DeformCandidate &candidate : deform_candidates) {
		const uint32_t surface_count = mesh_storage->mesh_get_surface_count(candidate.mesh);
		for (uint32_t i = 0; i < surface_count; i++) {
			Copy copy;
			copy.source = mesh_storage->mesh_instance_surface_get_deformed_buffer(candidate.mesh_instance, i);
			if (copy.source.is_null()) {
				continue;
			}
			copy.geometry = _ensure_deformed_geometry(candidate.mesh_instance, candidate.mesh, i);
			if (copy.geometry == INVALID_GEOMETRY) {
				continue;
			}
			const uint64_t format = mesh_storage->mesh_surface_get_format(mesh_storage->mesh_get_surface(candidate.mesh, i));
			if (format & RSE::ARRAY_FORMAT_NORMAL) {
				copy.normal_stride = (format & RSE::ARRAY_FORMAT_TANGENT) ? 2 : 1;
			}
			copies.push_back(copy);

			Geometry &g = geometries[copy.geometry];
			g.deform_version = mesh_storage->mesh_instance_get_deform_version(candidate.mesh_instance);
			g.updated_frame = frame;
			g.updates++;
			// The id spreads the builds of instances that appeared together over the frames. An outdated BLAS cannot be
			// refit: that would read the retired heaps, which no longer get the vertices.
			if (g.blas_outdated || (g.updates + copy.geometry) % REFITS_PER_BUILD == 0) {
				geometries.queue_build(copy.geometry);
			}
		}
	}
	deformed_updates = copies.size();
	if (copies.is_empty()) {
		return;
	}

	// The heaps have their final place now: making room above may have moved them.
	RenderingDevice *rd = RD::get_singleton();
	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	const RID shader = deform_shader.version_get_shader(deform_shader_version, 0);
	const RID heap_set = cache->get_cache(shader, 0,
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, position_heap),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, attribute_heap));

	rd->draw_command_begin_label("Ray Tracing Deformed Geometry");
	RD::ComputeListID compute_list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(compute_list, deform_pipeline.get_rid());
	rd->compute_list_bind_uniform_set(compute_list, heap_set, 0);
	for (const Copy &copy : copies) {
		const Geometry &g = geometries[copy.geometry];
		const RID source_set = cache->get_cache(shader, 1, RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, copy.source));
		rd->compute_list_bind_uniform_set(compute_list, source_set, 1);
		const DeformPushConstant push_constant = { g.vertex_count, g.vertex_offset, g.rest_vertex_offset, copy.normal_stride };
		rd->compute_list_set_push_constant(compute_list, &push_constant, sizeof(DeformPushConstant));
		rd->compute_list_dispatch_threads(compute_list, g.vertex_count, 1, 1);
	}
	rd->compute_list_end();

	for (const Copy &copy : copies) {
		if (geometries[copy.geometry].built) { // Otherwise _build_pending_blas() builds it from these vertices.
			rd->blas_update(geometries[copy.geometry].blas);
		}
	}
	rd->draw_command_end_label();
}

/* SCENARIOS */

void RayTracingScene::_material_record(RID p_material, InstanceRecord &r_record) {
	HashMap<RID, InstanceRecord>::Iterator E = material_cache.find(p_material);
	if (E) {
		r_record = E->value;
		return;
	}

	InstanceRecord record;

	// Constant colours only for now: albedo textures are averaged in later through a material cache (R7 step 2).
	Color albedo(0.7, 0.7, 0.7, 1.0);
	Color emission(0, 0, 0, 0);
	if (p_material.is_valid()) {
		MaterialStorage *material_storage = MaterialStorage::get_singleton();
		const Variant albedo_param = material_storage->material_get_param(p_material, SNAME("albedo"));
		if (albedo_param.get_type() == Variant::COLOR) {
			albedo = Color(albedo_param).srgb_to_linear();
		}
		const Variant emission_param = material_storage->material_get_param(p_material, SNAME("emission"));
		const Variant energy_param = material_storage->material_get_param(p_material, SNAME("emission_energy"));
		if (emission_param.get_type() == Variant::COLOR) {
			const float energy = energy_param.get_type() == Variant::FLOAT ? float(energy_param) : 1.0f;
			emission = Color(emission_param).srgb_to_linear() * energy;
		}
		if (material_storage->material_get_cull_mode(p_material) == RSE::CULL_MODE_DISABLED) {
			record.flags |= INSTANCE_FLAG_TWO_SIDED;
		}
		// A shader material without an albedo parameter counts as transparent if it blends.
		const float alpha = albedo_param.get_type() == Variant::COLOR ? albedo.a : 0.0f;
		// Not material_casts_shadows(): that also answers true for a blended material without a next pass.
		const MaterialStorage::ShaderData *shader_data = material_storage->material_get_shader_data(p_material);
		if (shader_data && is_see_through(shader_data->casts_shadows(), alpha)) {
			record.flags |= INSTANCE_FLAG_NO_PROBE_RAYS;
		}
	}

	record.albedo[0] = _pack_half2(albedo.r, albedo.g);
	record.albedo[1] = _pack_half2(albedo.b, albedo.a);
	record.emission[0] = _pack_half2(emission.r, emission.g);
	record.emission[1] = _pack_half2(emission.b, 0.0f);
	if (p_material.is_valid() && MaterialStorage::get_singleton()->material_has_alpha_coverage(p_material)) {
		const uint32_t layer = surface_cache.get_alpha_mask(p_material);
		if (layer != RayTracingSurfaceCache::INVALID) {
			record.flags |= INSTANCE_FLAG_ALPHA_MASK | (layer << INSTANCE_FLAGS_MASK_LAYER_SHIFT);
		}
	}
	material_cache.insert(p_material, record);
	r_record = record;
}

void RayTracingScene::_free_scenario(ScenarioData &p_data) {
	RenderingDevice *rd = RD::get_singleton();
	if (p_data.tlas.is_valid()) {
		rd->free_rid(p_data.tlas);
		p_data.tlas = RID();
	}
	if (p_data.instance_buffer.is_valid()) {
		rd->free_rid(p_data.instance_buffer);
		p_data.instance_buffer = RID();
	}
	p_data.tlas_capacity = 0;
	p_data.instance_capacity = 0;
	p_data.instance_count = 0;
}

Transform3D RayTracingScene::multimesh_item_transform(const float *p_item) {
	Transform3D transform;
	for (int row = 0; row < 3; row++) {
		transform.basis.rows[row] = Vector3(p_item[row * 4 + 0], p_item[row * 4 + 1], p_item[row * 4 + 2]);
		transform.origin[row] = p_item[row * 4 + 3];
	}
	return transform;
}

bool RayTracingScene::is_transform_traceable(const Transform3D &p_transform) {
	return p_transform.is_finite() && p_transform.basis.determinant() != 0;
}

BitField<RD::AccelerationStructureInstanceFlagBits> RayTracingScene::get_tlas_instance_flags(const InstanceRecord &p_record) {
	BitField<RD::AccelerationStructureInstanceFlagBits> flags = RD::ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT;
	if (p_record.flags & (INSTANCE_FLAG_ALPHA_MASK | INSTANCE_FLAG_NO_PROBE_RAYS)) {
		// Rays decide in rt_candidate_covered.
		flags.set_flag(RD::ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT);
	}
	return flags;
}

bool RayTracingScene::add_tlas_instances(RD::AccelerationStructureInstance p_instance, const Transform3D &p_transform, const float *p_items, uint32_t p_item_stride, uint32_t p_item_count, LocalVector<RD::AccelerationStructureInstance> &r_instances) {
	for (uint32_t item = 0; item < p_item_count; item++) {
		p_instance.transform = p_items ? p_transform * multimesh_item_transform(p_items + item * p_item_stride) : p_transform;
		if (!is_transform_traceable(p_instance.transform)) {
			continue;
		}
		if (r_instances.size() >= MAX_TLAS_INSTANCES) {
			return false;
		}
		r_instances.push_back(p_instance);
	}
	return true;
}

void RayTracingScene::pack_lightmap_capture(const Color *p_sh, InstanceRecord &r_record) {
	// Cosine convolution of the first two SH bands, as the scene shader evaluates captures.
	constexpr float C0 = 0.886227f;
	constexpr float C1 = 1.023327f;
	const Color irradiance = p_sh[0] * C0;
	const float luminance = irradiance.get_luminance();
	Vector3 direction;
	if (luminance > 1e-6f) {
		// SH order: y, z, x. At most 2, reached by light from a single direction.
		direction = Vector3(p_sh[3].get_luminance(), p_sh[1].get_luminance(), p_sh[2].get_luminance()) * (C1 / luminance);
		direction = direction.limit_length(2.0f) * 0.5f;
	}
	r_record.lightmap_uv_scale[0] = _pack_half2(MAX(irradiance.r, 0.0f), MAX(irradiance.g, 0.0f));
	r_record.lightmap_uv_scale[1] = _pack_half2(MAX(irradiance.b, 0.0f), 0.0f);
	r_record.lightmap = LIGHTMAP_CAPTURE;
	for (int i = 0; i < 3; i++) {
		r_record.lightmap |= (uint32_t(int32_t(Math::round(direction[i] * 127.0f))) & 0xFF) << (8 + i * 8);
	}
}

uint8_t RayTracingScene::_instance_mask(const RendererSceneRender::RayTracingInstance &p_instance) {
	const RenderGeometryInstanceBase *geometry = static_cast<const RenderGeometryInstanceBase *>(p_instance.geometry);
	return (p_instance.visible ? layers_to_mask(geometry->layer_mask) : 0) | (p_instance.casts_shadows ? MASK_SHADOW_CASTER : 0);
}

void RayTracingScene::_add_instance(ScenarioData &p_data, const RendererSceneRender::RayTracingInstance &p_instance, bool p_multimesh) {
	const RenderGeometryInstanceBase *geometry = static_cast<const RenderGeometryInstanceBase *>(p_instance.geometry);
	const uint8_t mask = _instance_mask(p_instance);
	if (mask == 0) {
		return;
	}

	MeshStorage *mesh_storage = MeshStorage::get_singleton();
	RID mesh = geometry->data->base;
	uint32_t item_count = 1;
	const float *items = nullptr;
	uint32_t item_stride = 0;
	if (p_multimesh) {
		items = mesh_storage->multimesh_get_ray_tracing_items(mesh, item_stride);
		item_count = mesh_storage->multimesh_get_instances_to_draw(mesh);
		mesh = mesh_storage->multimesh_get_mesh(mesh);
		if (!items || item_count == 0 || !mesh_storage->owns_mesh(mesh)) { // The mesh may have been freed.
			return;
		}
	}
	uint32_t surface_count = 0;
	const RID *surface_materials = mesh_storage->mesh_get_surface_count_and_materials(mesh, surface_count);
	if (!surface_materials) {
		return;
	}

	// One card set per mesh and material set, shared by every instance drawn the same way.
	const uint32_t card_set = surface_cache.get_card_set(mesh, mesh_storage->mesh_get_aabb(mesh), geometry->data->material_override, geometry->data->surface_materials);

	uint32_t lightmap = NO_LIGHTMAP;
	uint32_t lightmap_uv_scale[2] = {};
	if (p_instance.lightmap_instance.is_valid()) {
		const uint32_t slot = _lightmap_slot(p_data, p_instance.lightmap_instance);
		if (slot != NO_LIGHTMAP) {
			lightmap = slot | (uint32_t(MAX(p_instance.lightmap_slice, 0)) << 16);
			const Rect2 &uv_scale = p_instance.lightmap_uv_scale;
			lightmap_uv_scale[0] = _pack_half2(uv_scale.position.x, uv_scale.position.y);
			lightmap_uv_scale[1] = _pack_half2(uv_scale.size.x, uv_scale.size.y);
		}
	} else if (p_instance.lightmap_capture_sh) {
		InstanceRecord capture;
		pack_lightmap_capture(p_instance.lightmap_capture_sh, capture);
		lightmap = capture.lightmap;
		lightmap_uv_scale[0] = capture.lightmap_uv_scale[0];
		lightmap_uv_scale[1] = capture.lightmap_uv_scale[1];
	}

	for (uint32_t i = 0; i < surface_count; i++) {
		uint32_t id = INVALID_GEOMETRY;
		if (!p_multimesh && geometry->mesh_instance.is_valid()) {
			id = mesh_storage->mesh_instance_surface_get_ray_tracing_geometry(geometry->mesh_instance, i);
		}
		if (id == INVALID_GEOMETRY) {
			id = mesh_storage->mesh_surface_get_ray_tracing_geometry(mesh_storage->mesh_get_surface(mesh, i));
		}
		if (!geometries.is_built(id)) {
			continue;
		}
		const Geometry &g = geometries[id];

		const RID material = RayTracingSurfaceCache::get_surface_material(geometry->data->material_override, geometry->data->surface_materials, surface_materials, i);

		InstanceRecord record;
		_material_record(material, record);
		record.vertex_offset = g.vertex_offset;
		record.index_offset = g.index_offset;
		record.rest_vertex_offset = g.rest_vertex_offset;
		record.card_set = card_set;
		if (!geometry->data->use_baked_light && !geometry->data->use_dynamic_gi) {
			record.flags |= INSTANCE_FLAG_NO_PROBE_RAYS;
		}
		record.lightmap = lightmap;
		record.lightmap_uv_scale[0] = lightmap_uv_scale[0];
		record.lightmap_uv_scale[1] = lightmap_uv_scale[1];

		RD::AccelerationStructureInstance as_instance;
		as_instance.id = instance_records.size();
		as_instance.mask = mask;
		as_instance.flags = get_tlas_instance_flags(record);
		as_instance.blas = g.blas;
		instance_records.push_back(record);

		if (!add_tlas_instances(as_instance, geometry->transform, items, item_stride, item_count, tlas_instances)) {
			WARN_PRINT_ONCE(vformat("Ray tracing: the scene has more than %d mesh and multimesh instances. The rest are not traced.", MAX_TLAS_INSTANCES));
			return;
		}
	}
}

void RayTracingScene::update_scenario(RID p_scenario, Span<RendererSceneRender::RayTracingInstance> p_instances, const Vector3 &p_camera_position) {
	if (!enabled) {
		return;
	}
	current_scenario = p_scenario;

	ScenarioData *sd = scenarios.getptr(p_scenario);
	if (!sd) {
		sd = &scenarios.insert(p_scenario, ScenarioData())->value;
	}
	const uint64_t frame = RSG::rasterizer->get_frame_number();
	if (maintained_frame != frame) {
		// Before any TLAS and instance record of the frame is made.
		maintained_frame = frame;
		_maintain_heaps();
	}
	if (sd->built_frame == frame && sd->built_geometry_version == geometry_version) {
		return; // Another viewport of this scenario already built it this frame.
	}

	_update_deformed_geometries(p_instances, p_camera_position);
	_build_pending_blas();
	sd->built_frame = frame;
	sd->built_geometry_version = geometry_version;

	material_cache.clear();
	tlas_instances.clear();
	instance_records.clear();
	sd->lightmap_count = 0;

	// Multimeshes last: if the scene is over the limit, scattered items go before single meshes do.
	for (const RSE::InstanceType type : { RSE::INSTANCE_MESH, RSE::INSTANCE_MULTIMESH }) {
		for (const RendererSceneRender::RayTracingInstance &instance : p_instances) {
			if (static_cast<RenderGeometryInstanceBase *>(instance.geometry)->data->base_type == type) {
				_add_instance(*sd, instance, type == RSE::INSTANCE_MULTIMESH);
			}
		}
	}

	surface_cache.update();
	_update_frame_ubo(*sd);

	const uint32_t count = tlas_instances.size();
	sd->instance_count = count;
	if (count == 0) {
		return;
	}

	RenderingDevice *rd = RD::get_singleton();
	if (sd->tlas_capacity < count) {
		if (sd->tlas.is_valid()) {
			rd->free_rid(sd->tlas);
		}
		sd->tlas_capacity = MAX(Math::next_power_of_2(count), MIN_INSTANCES);
		sd->tlas = rd->tlas_create(sd->tlas_capacity, RD::ACCELERATION_STRUCTURE_PREFER_FAST_BUILD_BIT);
	}
	if (sd->instance_capacity < instance_records.size()) {
		if (sd->instance_buffer.is_valid()) {
			rd->free_rid(sd->instance_buffer);
		}
		sd->instance_capacity = MAX(Math::next_power_of_2(instance_records.size()), MIN_INSTANCES);
		sd->instance_buffer = rd->storage_buffer_create(sd->instance_capacity * sizeof(InstanceRecord));
	}
	ERR_FAIL_COND(sd->tlas.is_null() || sd->instance_buffer.is_null());

	rd->draw_command_begin_label("Ray Tracing TLAS Build");
	rd->buffer_update(sd->instance_buffer, 0, instance_records.size() * sizeof(InstanceRecord), instance_records.ptr());
	const Error err = rd->tlas_build(sd->tlas, Span<RD::AccelerationStructureInstance>(tlas_instances.ptr(), count), true);
	rd->draw_command_end_label();
	if (err != OK) {
		sd->instance_count = 0;
	}
}

uint32_t RayTracingScene::_lightmap_slot(ScenarioData &p_data, RID p_lightmap_instance) {
	for (uint32_t i = 0; i < p_data.lightmap_count; i++) {
		if (p_data.lightmaps[i] == p_lightmap_instance) {
			return i;
		}
	}
	LightStorage *light_storage = LightStorage::get_singleton();
	if (p_data.lightmap_count >= MAX_LIGHTMAPS || !light_storage->owns_lightmap_instance(p_lightmap_instance)) {
		return NO_LIGHTMAP; // Beyond eight lightmaps, hits fall back to the environment ambient.
	}
	const RID lightmap = light_storage->lightmap_instance_get_lightmap(p_lightmap_instance);
	if (lightmap.is_null() || light_storage->lightmap_get_texture(lightmap).is_null()) {
		return NO_LIGHTMAP;
	}
	p_data.lightmaps[p_data.lightmap_count] = p_lightmap_instance;
	return p_data.lightmap_count++;
}

void RayTracingScene::_update_frame_ubo(const ScenarioData &p_data) {
	FrameUBO ubo = {};
	const Vector3 sun = frame_lighting.sun_direction.normalized();
	ubo.sun_direction[0] = sun.x;
	ubo.sun_direction[1] = sun.y;
	ubo.sun_direction[2] = sun.z;
	ubo.sun_direction[3] = frame_lighting.has_sun ? 1.0f : 0.0f;
	ubo.sun_color[0] = frame_lighting.sun_color.r;
	ubo.sun_color[1] = frame_lighting.sun_color.g;
	ubo.sun_color[2] = frame_lighting.sun_color.b;
	ubo.sun_color[3] = frame_lighting.sun_baked ? 1.0f : 0.0f;
	ubo.ambient_color[0] = frame_lighting.ambient_color.r;
	ubo.ambient_color[1] = frame_lighting.ambient_color.g;
	ubo.ambient_color[2] = frame_lighting.ambient_color.b;
	ubo.ambient_color[3] = frame_lighting.sky_radiance.is_valid() ? frame_lighting.sky_mix : 0.0f;
	const Basis to_sky = frame_lighting.sky_orientation.inverse();
	for (int row = 0; row < 3; row++) {
		ubo.to_sky[row][0] = to_sky.rows[row].x;
		ubo.to_sky[row][1] = to_sky.rows[row].y;
		ubo.to_sky[row][2] = to_sky.rows[row].z;
	}
	ubo.to_sky[0][3] = frame_lighting.sky_energy;
	ubo.to_sky[1][3] = frame_lighting.sky_border_size;
	ubo.to_sky[2][3] = frame_lighting.sun_indirect_energy;

	LightStorage *light_storage = LightStorage::get_singleton();
	for (uint32_t i = 0; i < p_data.lightmap_count; i++) {
		const RID lightmap = light_storage->lightmap_instance_get_lightmap(p_data.lightmaps[i]);
		const Basis to_lightmap = light_storage->lightmap_instance_get_transform(p_data.lightmaps[i]).basis.inverse();
		FrameUBO::Lightmap &lm = ubo.lightmaps[i];
		for (int row = 0; row < 3; row++) {
			lm.to_lightmap[row][0] = to_lightmap.rows[row].x;
			lm.to_lightmap[row][1] = to_lightmap.rows[row].y;
			lm.to_lightmap[row][2] = to_lightmap.rows[row].z;
		}
		// Physical light units would scale this by the camera's exposure normalization over the baked one.
		lm.params[0] = 1.0f;
		lm.params[1] = light_storage->lightmap_uses_spherical_harmonics(lightmap) ? 1.0f : 0.0f;
	}
	RD::get_singleton()->buffer_update(frame_ubo, 0, sizeof(FrameUBO), &ubo);
}

void RayTracingScene::set_frame_lighting(const FrameLighting &p_lighting) {
	if (!enabled) {
		return;
	}
	frame_lighting = p_lighting;
	const ScenarioData *sd = scenarios.getptr(current_scenario);
	if (sd) {
		_update_frame_ubo(*sd);
	}
}

void RayTracingScene::set_probe_volumes(const ProbeGI::ActiveVolumes &p_volumes) {
	if (!enabled) {
		return;
	}
	const bool upload = p_volumes.count > 0 || probe_volumes.count > 0;
	probe_volumes = p_volumes;
	if (!upload) {
		return; // Most scenes have no volumes, and the buffer already says so.
	}
	ProbeVolumesUBO ubo = {};
	for (uint32_t i = 0; i < p_volumes.count; i++) {
		ubo.volumes[i] = p_volumes.ubos[i];
		const uint32_t lights_size = p_volumes.lights[i].size() * sizeof(float);
		if (lights_size > 0) {
			RD::get_singleton()->buffer_update(probe_lights_buffer, i * ProbeGI::MAX_LIGHTS * ProbeGI::LIGHT_FLOATS * sizeof(float), lights_size, p_volumes.lights[i].ptr());
		}
	}
	ubo.count = p_volumes.count;
	RD::get_singleton()->buffer_update(probe_volumes_ubo, 0, sizeof(ProbeVolumesUBO), &ubo);
}

void RayTracingScene::scenario_free(RID p_scenario) {
	ScenarioData *sd = scenarios.getptr(p_scenario);
	if (!sd) {
		return;
	}
	_free_scenario(*sd);
	scenarios.erase(p_scenario);
	if (current_scenario == p_scenario) {
		current_scenario = RID();
	}
}

bool RayTracingScene::has_current_tlas() const {
	if (!enabled) {
		return false;
	}
	const ScenarioData *sd = scenarios.getptr(current_scenario);
	return sd && sd->instance_count > 0 && sd->tlas.is_valid();
}

Vector<RD::Uniform> RayTracingScene::get_scene_uniforms(bool p_probe_volumes) const {
	Vector<RD::Uniform> uniforms;
	const ScenarioData *sd = scenarios.getptr(current_scenario);
	ERR_FAIL_NULL_V(sd, uniforms);

	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 0, sd->tlas));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, position_heap));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, index_heap));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, attribute_heap));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 4, sd->instance_buffer));

	MaterialStorage *material_storage = MaterialStorage::get_singleton();
	const RID linear = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID nearest = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 5, surface_cache.get_card_buffer()));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 6, Vector<RID>{ linear, surface_cache.get_albedo_atlas() }));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 7, Vector<RID>{ linear, surface_cache.get_emission_atlas() }));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 8, Vector<RID>{ nearest, surface_cache.get_depth_atlas() }));

	LightStorage *light_storage = LightStorage::get_singleton();
	const RID black = TextureStorage::get_singleton()->texture_rd_get_default(TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK);
	RD::Uniform lightmap_textures;
	lightmap_textures.uniform_type = RD::UNIFORM_TYPE_TEXTURE;
	lightmap_textures.binding = 9;
	for (uint32_t i = 0; i < MAX_LIGHTMAPS; i++) {
		RID texture;
		if (i < sd->lightmap_count) {
			texture = TextureStorage::get_singleton()->texture_get_rd_texture(light_storage->lightmap_get_texture(light_storage->lightmap_instance_get_lightmap(sd->lightmaps[i])));
		}
		lightmap_textures.append_id(texture.is_valid() ? texture : black);
	}
	uniforms.push_back(lightmap_textures);
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 10, linear));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 11, frame_ubo));
	const RID linear_repeat = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_ENABLED);
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 12, Vector<RID>{ linear_repeat, surface_cache.get_mask_array() }));
	RID sky = frame_lighting.sky_radiance;
	if (sky.is_null()) {
		sky = TextureStorage::get_singleton()->texture_rd_get_default(radiance_array ? TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK : TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	}
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 13, Vector<RID>{ material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR_WITH_MIPMAPS, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED), sky }));
	if (!p_probe_volumes) {
		return uniforms;
	}

	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 14, probe_volumes_ubo));
	const RID black_2d = TextureStorage::get_singleton()->texture_rd_get_default(TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	const RID *probe_textures[3] = { probe_volumes.irradiance, probe_volumes.depth, probe_volumes.offsets };
	for (uint32_t i = 0; i < 3; i++) {
		RD::Uniform textures;
		textures.uniform_type = RD::UNIFORM_TYPE_TEXTURE;
		textures.binding = 15 + i;
		for (uint32_t j = 0; j < ProbeGI::MAX_VOLUMES; j++) {
			textures.append_id(j < probe_volumes.count ? probe_textures[i][j] : black_2d);
		}
		uniforms.push_back(textures);
	}
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 18, probe_lights_buffer));
	// The sky may have replaced its texture since the relight.
	const bool sky_exists = probe_volumes.sky.is_valid() && RD::get_singleton()->texture_is_valid(probe_volumes.sky);
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 19, sky_exists ? probe_volumes.sky : TextureStorage::get_singleton()->texture_rd_get_default(radiance_array ? TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK : TextureStorage::DEFAULT_RD_TEXTURE_BLACK)));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 20, material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR_WITH_MIPMAPS, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED)));
	return uniforms;
}

/* DEBUG VIEW */

void RayTracingScene::draw_debug(RID p_output, const Size2i &p_size, const DebugParams &p_params) {
	ERR_FAIL_COND(!has_current_tlas());
	RenderingDevice *rd = RD::get_singleton();

	DebugUBO ubo = {};
	MaterialStorage::store_camera(p_params.projection.inverse(), ubo.inv_projection);
	MaterialStorage::store_transform(p_params.cam_transform, ubo.cam_to_world);
	ubo.sky_color[0] = p_params.sky_color.r;
	ubo.sky_color[1] = p_params.sky_color.g;
	ubo.sky_color[2] = p_params.sky_color.b;
	ubo.sky_color[3] = p_params.exposure;
	ubo.ground_color[0] = p_params.ground_color.r;
	ubo.ground_color[1] = p_params.ground_color.g;
	ubo.ground_color[2] = p_params.ground_color.b;
	ubo.size[0] = p_size.x;
	ubo.size[1] = p_size.y;
	ubo.cull_mask = p_params.cull_mask;
	ubo.mode = p_params.mode;
	ubo.orthogonal = p_params.orthogonal ? 1 : 0;
	rd->buffer_update(debug_ubo, 0, sizeof(DebugUBO), &ubo);

	const RID shader = debug_shader.version_get_shader(debug_shader_version, 0);
	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	const Vector<RD::Uniform> scene_uniforms = get_scene_uniforms();
	LocalVector<RD::Uniform> scene_uniform_list;
	for (const RD::Uniform &u : scene_uniforms) {
		scene_uniform_list.push_back(u);
	}
	const RID scene_set = cache->get_cache_vec(shader, 0, scene_uniform_list);
	const RID output_set = cache->get_cache(shader, 1,
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 0, p_output),
			RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 1, debug_ubo));

	rd->draw_command_begin_label("Ray Tracing Debug");
	RD::ComputeListID compute_list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(compute_list, debug_pipeline.get_rid());
	rd->compute_list_bind_uniform_set(compute_list, scene_set, 0);
	rd->compute_list_bind_uniform_set(compute_list, output_set, 1);
	rd->compute_list_dispatch_threads(compute_list, p_size.x, p_size.y, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}

/* REFLECTIONS */

void RayTracingScene::trace_reflections(const ReflectionParams &p_params) {
	if (!has_current_tlas()) {
		return;
	}
	RenderingDevice *rd = RD::get_singleton();

	ReflectionUBO ubo = {};
	MaterialStorage::store_camera(p_params.projection.inverse(), ubo.inv_projection);
	MaterialStorage::store_transform(p_params.cam_transform, ubo.cam_to_world);
	ubo.eye_offset[0] = p_params.eye_offset.x;
	ubo.eye_offset[1] = p_params.eye_offset.y;
	ubo.eye_offset[2] = p_params.eye_offset.z;
	ubo.size[0] = p_params.size.x;
	ubo.size[1] = p_params.size.y;
	ubo.cull_mask = p_params.cull_mask;
	ubo.orthogonal = p_params.orthogonal ? 1 : 0;
	ubo.max_distance = p_params.max_distance;
	ubo.mipmaps = float(p_params.mipmaps);
	ubo.projection_scale[0] = Math::abs(p_params.projection.columns[0][0]);
	ubo.projection_scale[1] = Math::abs(p_params.projection.columns[1][1]);
	rd->buffer_update(reflections_ubo, 0, sizeof(ReflectionUBO), &ubo);

	const RID shader = reflections_shader.version_get_shader(reflections_shader_version, 0);
	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	const Vector<RD::Uniform> scene_uniforms = get_scene_uniforms();
	LocalVector<RD::Uniform> scene_uniform_list;
	for (const RD::Uniform &u : scene_uniforms) {
		scene_uniform_list.push_back(u);
	}
	const RID nearest = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID scene_set = cache->get_cache_vec(shader, 0, scene_uniform_list);
	const RID pass_set = cache->get_cache(shader, 1,
			RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, Vector<RID>{ nearest, p_params.depth }),
			RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 1, Vector<RID>{ nearest, p_params.normal_roughness }),
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, p_params.ssr),
			RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 3, reflections_ubo),
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 4, p_params.mip_level));

	rd->draw_command_begin_label("Ray Traced Reflections");
	RD::ComputeListID compute_list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(compute_list, reflections_pipeline.get_rid());
	rd->compute_list_bind_uniform_set(compute_list, scene_set, 0);
	rd->compute_list_bind_uniform_set(compute_list, pass_set, 1);
	rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}

/* SUN SHADOWS */

template <typename T>
static void _fill_screen_pass_ubo(const RayTracingScene::ScreenPassParams &p_params, T &r_ubo) {
	MaterialStorage::store_camera(p_params.projection, r_ubo.projection);
	MaterialStorage::store_camera(p_params.projection.inverse(), r_ubo.inv_projection);
	MaterialStorage::store_transform(p_params.cam_transform, r_ubo.cam_to_world);
	MaterialStorage::store_transform(p_params.prev_cam_transform.affine_inverse() * p_params.cam_transform, r_ubo.view_to_prev_view);
	MaterialStorage::store_camera(p_params.prev_projection, r_ubo.prev_projection);
	r_ubo.size[0] = p_params.size.x;
	r_ubo.size[1] = p_params.size.y;
	r_ubo.frame = p_params.frame;
	r_ubo.orthogonal = p_params.orthogonal ? 1 : 0;
	r_ubo.pixel_size = 2.0f / (Math::abs(p_params.projection.columns[1][1]) * p_params.size.y);
	r_ubo.lod_threshold = p_params.lod_threshold;
	r_ubo.history_valid = p_params.history_valid ? 1 : 0;
}

void RayTracingScene::trace_gather(const GatherParams &p_params) {
	ERR_FAIL_COND(!has_current_tlas());
	RenderingDevice *rd = RD::get_singleton();

	const Size2i gather_size = (p_params.size + Size2i(1, 1)) / 2;
	GatherUBO ubo = {};
	_fill_screen_pass_ubo(p_params, ubo);
	ubo.gather_size[0] = gather_size.x;
	ubo.gather_size[1] = gather_size.y;
	ubo.output_shift = p_params.ambient_half_size ? 1 : 0;
	rd->buffer_update(gather_ubo, 0, sizeof(GatherUBO), &ubo);

	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	const RID nearest = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const auto input = [&](int p_binding, RID p_texture) {
		return RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, p_binding, Vector<RID>{ nearest, p_texture });
	};
	const auto output = [](int p_binding, RID p_texture) {
		return RD::Uniform(RD::UNIFORM_TYPE_IMAGE, p_binding, p_texture);
	};
	const RD::Uniform u_depth = input(0, p_params.depth);
	const RD::Uniform u_normal_roughness = input(1, p_params.normal_roughness);
	const RD::Uniform u_params(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 2, gather_ubo);

	rd->draw_command_begin_label("Ray Traced Final Gather");
	RD::ComputeListID compute_list = rd->compute_list_begin();
	const auto bind_pipeline = [&](GatherMode p_mode) {
		rd->compute_list_bind_compute_pipeline(compute_list, gather_pipelines[p_mode].get_rid());
		return gather_shader.version_get_shader(gather_shader_version, p_mode);
	};

	{
		const RID shader = bind_pipeline(GATHER_MODE_TRACE);
		LocalVector<RD::Uniform> scene_uniforms;
		for (const RD::Uniform &u : get_scene_uniforms()) {
			scene_uniforms.push_back(u);
		}
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache_vec(shader, 0, scene_uniforms), 0);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 1, u_depth, u_normal_roughness, u_params, output(3, p_params.trace)), 1);
		rd->compute_list_dispatch_threads(compute_list, gather_size.x, gather_size.y, 1);
		rd->compute_list_add_barrier(compute_list);
	}
	{
		const RID shader = bind_pipeline(GATHER_MODE_TEMPORAL);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.trace), input(4, p_params.prev_history), input(5, p_params.prev_guide), input(6, p_params.prev_stats), output(7, p_params.accumulated), output(8, p_params.guide), output(9, p_params.stats)), 0);
		rd->compute_list_dispatch_threads(compute_list, gather_size.x, gather_size.y, 1);
		rd->compute_list_add_barrier(compute_list);
	}
	{
		// The first pass is part of the history, so it repeats every frame and adds up: it has to fade out as the frames do its
		// work. The second only cleans up what is shown.
		const RID shader = bind_pipeline(GATHER_MODE_BLUR);
		const RID sources[2] = { p_params.accumulated, p_params.history };
		const RID targets[2] = { p_params.history, p_params.filtered };
		for (int i = 0; i < 2; i++) {
			GatherBlurPushConstant push_constant = {};
			push_constant.min_radius = i == 0 ? 0.0f : 2.0f;
			push_constant.frames_falloff = i == 0 ? 1.0f : 0.05f;
			push_constant.rotation = Math::fmod(p_params.frame * 0.618034f + i * 0.5f, 1.0f);
			rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 0, u_depth, u_normal_roughness, u_params, input(3, sources[i]), input(4, p_params.guide), output(5, targets[i])), 0);
			rd->compute_list_set_push_constant(compute_list, &push_constant, sizeof(GatherBlurPushConstant));
			rd->compute_list_dispatch_threads(compute_list, gather_size.x, gather_size.y, 1);
			rd->compute_list_add_barrier(compute_list);
		}
	}
	{
		const RID shader = bind_pipeline(GATHER_MODE_RESOLVE);
		const Size2i ambient_size = p_params.ambient_half_size ? p_params.size / 2 : p_params.size;
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.filtered), output(4, p_params.ambient)), 0);
		rd->compute_list_dispatch_threads(compute_list, ambient_size.x, ambient_size.y, 1);
	}

	rd->compute_list_end();
	rd->draw_command_end_label();
}

void RayTracingScene::trace_sun_shadows(const SunShadowParams &p_params) {
	ERR_FAIL_COND(!has_current_tlas());
	RenderingDevice *rd = RD::get_singleton();

	SunShadowUBO ubo = {};
	_fill_screen_pass_ubo(p_params, ubo);
	const Vector3 sun_view = p_params.cam_transform.basis.xform_inv(p_params.sun_direction).normalized();
	for (int i = 0; i < 3; i++) {
		ubo.sun_direction[i] = p_params.sun_direction[i];
		ubo.sun_direction_view[i] = sun_view[i];
	}
	ubo.sun_direction[3] = p_params.sun_tan_radius;
	rd->buffer_update(sun_shadows_ubo, 0, sizeof(SunShadowUBO), &ubo);

	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	const RID nearest = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RD::Uniform u_depth(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, Vector<RID>{ nearest, p_params.depth });
	const RD::Uniform u_normal_roughness(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 1, Vector<RID>{ nearest, p_params.normal_roughness });
	const RD::Uniform u_params(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 2, sun_shadows_ubo);

	rd->draw_command_begin_label("Ray Traced Sun Shadows");
	RD::ComputeListID compute_list = rd->compute_list_begin();

	{
		LocalVector<RD::Uniform> scene_uniforms;
		for (const RD::Uniform &u : get_scene_uniforms()) {
			scene_uniforms.push_back(u);
		}
		const RID shader = sun_shadows_shader.version_get_shader(sun_shadows_shader_version, SUN_SHADOW_MODE_TRACE);
		rd->compute_list_bind_compute_pipeline(compute_list, sun_shadows_pipelines[SUN_SHADOW_MODE_TRACE].get_rid());
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache_vec(shader, 0, scene_uniforms), 0);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 1, u_depth, u_normal_roughness, u_params, RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 3, p_params.trace)), 1);
		rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
	}

	if (p_params.sun_tan_radius > 0.0f) {
		rd->compute_list_add_barrier(compute_list);

		RID shader = sun_shadows_shader.version_get_shader(sun_shadows_shader_version, SUN_SHADOW_MODE_TEMPORAL);
		rd->compute_list_bind_compute_pipeline(compute_list, sun_shadows_pipelines[SUN_SHADOW_MODE_TEMPORAL].get_rid());
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 0, u_depth, u_normal_roughness, u_params, RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 3, Vector<RID>{ nearest, p_params.trace }), RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 4, Vector<RID>{ nearest, p_params.prev_history }), RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 5, p_params.history)), 0);
		rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
		rd->compute_list_add_barrier(compute_list);

		shader = sun_shadows_shader.version_get_shader(sun_shadows_shader_version, SUN_SHADOW_MODE_FILTER);
		rd->compute_list_bind_compute_pipeline(compute_list, sun_shadows_pipelines[SUN_SHADOW_MODE_FILTER].get_rid());
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(shader, 0, u_depth, u_normal_roughness, u_params, RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 3, Vector<RID>{ nearest, p_params.history }), RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 4, p_params.filtered)), 0);
		rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
	}

	rd->compute_list_end();
	rd->draw_command_end_label();
}

RayTracingScene::Stats RayTracingScene::get_stats() const {
	Stats stats;
	if (!enabled) {
		return stats;
	}
	{
		MutexLock lock(geometry_upload_mutex);
		stats.geometries = geometries.get_geometry_count() + geometry_uploads.size();
		stats.pending_blas = geometries.get_build_queue().size() + geometry_uploads.size();
	}
	stats.deformed_geometries = geometries.get_deformed_count();
	stats.deformed_updates = deformed_updates;
	stats.triangles = geometries.get_triangle_count();
	const ScenarioData *sd = scenarios.getptr(current_scenario);
	stats.instances = sd ? sd->instance_count : 0;
	stats.lightmaps = sd ? sd->lightmap_count : 0;
	stats.cards = surface_cache.get_stats();
	stats.heap_bytes = _heap_bytes(geometries.get_capacity()) + retired_bytes;
	return stats;
}
