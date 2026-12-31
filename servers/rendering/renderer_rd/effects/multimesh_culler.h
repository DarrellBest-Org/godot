/**************************************************************************/
/*  multimesh_culler.h                                                    */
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

#include "servers/rendering/renderer_rd/shaders/effects/multimesh_cull.glsl.gen.h"

namespace RendererRD {

// Frustum culling of the instances of a MultiMesh in compute. The instances that stay are copied to a buffer of their
// own, in the same order and the same layout, and their number goes into indirect draw commands.
class MultiMeshCuller {
public:
	// Every device can dispatch this many workgroups, with one for each chunk of instances.
	static constexpr uint32_t CHUNK_SIZE = 64;
	static constexpr uint32_t MAX_INSTANCES = 65535 * CHUNK_SIZE;

	// Kept for each MultiMesh.
	struct Buffers {
		RID params;
		RID culled; // The instances that stay, then their previous transforms if they have them.
		RID chunks;
		RID blocks;
		RID commands;
		uint32_t culled_size = 0;
		uint32_t chunk_count = 0;
		uint32_t command_count = 0;

		void free();
	};

	struct Settings {
		Plane planes[6]; // In the space of the instances, not necessarily normalized.
		AABB mesh_aabb;
		RID instances;
		uint32_t instance_count = 0;
		uint32_t stride = 0; // In floats.
		uint32_t current_offset = 0; // In instances.
		uint32_t previous_offset = 0; // The same as the current one if nothing moved.
		const uint32_t *commands = nullptr; // The culler fills in the number of instances of each.
		uint32_t command_count = 0;
	};

private:
	enum Mode {
		MODE_CULL,
		MODE_BLOCK,
		MODE_TOTAL,
		MODE_COPY,
		MODE_MAX
	};

	static constexpr uint32_t BLOCK_SIZE = 128; // In chunks.

	// The same layout is in the shader.
	struct Params {
		float planes[6][4];
		float box_center[3];
		uint32_t instance_count;
		float box_extents[3];
		uint32_t stride;
		uint32_t current_offset;
		uint32_t previous_offset;
		uint32_t previous_target;
		uint32_t command_count;
	};
	static_assert(sizeof(Params) == 144);

	MultimeshCullShaderRD shader;
	RID shader_version;
	RID pipelines[MODE_MAX];

public:
	static constexpr uint32_t COMMAND_STRIDE = 5; // In 32-bit integers.

	MultiMeshCuller();
	~MultiMeshCuller();

	void cull(Buffers &p_buffers, const Settings &p_settings);
};

} // namespace RendererRD
