/**************************************************************************/
/*  multimesh_culler.cpp                                                  */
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

#include "multimesh_culler.h"

#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"
#include "servers/rendering/rendering_device.h"

using namespace RendererRD;

static void _free_buffer(RID &r_buffer) {
	if (r_buffer.is_valid()) {
		RD::get_singleton()->free_rid(r_buffer);
		r_buffer = RID();
	}
}

void MultiMeshCuller::Buffers::free() {
	_free_buffer(params);
	_free_buffer(culled);
	_free_buffer(chunks);
	_free_buffer(blocks);
	_free_buffer(commands);
	culled_size = 0;
	chunk_count = 0;
	command_count = 0;
}

MultiMeshCuller::MultiMeshCuller() {
	Vector<String> modes;
	modes.push_back("\n#define MODE_CULL\n");
	modes.push_back("\n#define MODE_BLOCK\n");
	modes.push_back("\n#define MODE_TOTAL\n");
	modes.push_back("\n#define MODE_COPY\n");
	shader.initialize(modes);
	shader_version = shader.version_create();
	for (int i = 0; i < MODE_MAX; i++) {
		pipelines[i] = RD::get_singleton()->compute_pipeline_create(shader.version_get_shader(shader_version, i));
	}
}

MultiMeshCuller::~MultiMeshCuller() {
	shader.version_free(shader_version);
}

void MultiMeshCuller::cull(Buffers &p_buffers, const Settings &p_settings) {
	RenderingDevice *rd = RD::get_singleton();
	ERR_FAIL_COND(p_settings.instance_count == 0 || p_settings.instance_count > MAX_INSTANCES);
	ERR_FAIL_COND(p_settings.command_count == 0);

	const bool has_previous = p_settings.previous_offset != p_settings.current_offset;
	const uint32_t chunk_count = Math::division_round_up(p_settings.instance_count, CHUNK_SIZE);
	const uint32_t block_count = Math::division_round_up(chunk_count, BLOCK_SIZE);
	const uint32_t culled_size = p_settings.instance_count * p_settings.stride * sizeof(float) * (has_previous ? 2 : 1);
	const uint32_t commands_size = p_settings.command_count * COMMAND_STRIDE * sizeof(uint32_t);

	if (p_buffers.params.is_null()) {
		p_buffers.params = rd->uniform_buffer_create(sizeof(Params));
	}
	if (p_buffers.culled_size < culled_size) {
		_free_buffer(p_buffers.culled);
		p_buffers.culled = rd->storage_buffer_create(culled_size);
		p_buffers.culled_size = culled_size;
	}
	if (p_buffers.chunk_count < chunk_count) {
		_free_buffer(p_buffers.chunks);
		_free_buffer(p_buffers.blocks);
		p_buffers.chunks = rd->storage_buffer_create(chunk_count * 4 * sizeof(uint32_t));
		p_buffers.blocks = rd->storage_buffer_create(block_count * sizeof(uint32_t));
		p_buffers.chunk_count = chunk_count;
	}
	if (p_buffers.command_count != p_settings.command_count) {
		_free_buffer(p_buffers.commands);
		p_buffers.commands = rd->storage_buffer_create(commands_size, Span<uint8_t>(), RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
		p_buffers.command_count = p_settings.command_count;
	}

	Params params;
	for (int i = 0; i < 6; i++) {
		const Plane &plane = p_settings.planes[i];
		params.planes[i][0] = plane.normal.x;
		params.planes[i][1] = plane.normal.y;
		params.planes[i][2] = plane.normal.z;
		params.planes[i][3] = plane.d;
	}
	const Vector3 center = p_settings.mesh_aabb.get_center();
	const Vector3 extents = p_settings.mesh_aabb.size * 0.5;
	for (int i = 0; i < 3; i++) {
		params.box_center[i] = center[i];
		params.box_extents[i] = extents[i];
	}
	params.instance_count = p_settings.instance_count;
	params.stride = p_settings.stride;
	params.current_offset = p_settings.current_offset;
	params.previous_offset = p_settings.previous_offset;
	params.previous_target = has_previous ? p_settings.instance_count : 0;
	params.command_count = p_settings.command_count;
	rd->buffer_update(p_buffers.params, 0, sizeof(Params), &params);
	rd->buffer_update(p_buffers.commands, 0, commands_size, p_settings.commands);

	const uint32_t groups[MODE_MAX] = { chunk_count, Math::division_round_up(block_count, CHUNK_SIZE), 1, chunk_count };
	RD::ComputeListID compute_list = rd->compute_list_begin();
	for (int i = 0; i < MODE_MAX; i++) {
		if (i > 0) {
			rd->compute_list_add_barrier(compute_list);
		}
		// Each mode uses some of these only, so that they need a set each.
		const RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache(
				shader.version_get_shader(shader_version, i), 0,
				RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, p_buffers.params),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, p_settings.instances),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, p_buffers.culled),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, p_buffers.chunks),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 4, p_buffers.blocks),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 5, p_buffers.commands));
		rd->compute_list_bind_compute_pipeline(compute_list, pipelines[i]);
		rd->compute_list_bind_uniform_set(compute_list, uniform_set, 0);
		rd->compute_list_dispatch(compute_list, groups[i], 1, 1);
	}
	rd->compute_list_end();
}
