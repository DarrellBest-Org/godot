/**************************************************************************/
/*  final_gather.h                                                        */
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

#include "core/templates/span.h"
#include "servers/rendering/renderer_rd/environment/screen_pass_params.h"
#include "servers/rendering/renderer_rd/pipeline_cache_rd.h"
#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_gather.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_gather_motion.glsl.gen.h"

namespace RendererRD {

class ProbeVolumeUniforms;
class RayTracingScene;

// Final gather: replaces the light that surfaces read from the probe GI volumes with light gathered per pixel. Its rays go
// through the ray tracing scene, or, on GPUs without ray queries, through the depth buffer. Everything after the rays (the
// accumulation over frames, the blur and the way back to full resolution) is the same for both.
class FinalGather {
public:
	// A surface that is not where it was in the previous frame, or has another shape. Triangles, as the prepass draws them.
	struct MovingSurface {
		RID vertex_array; // With the vertices of this frame and those of the previous one.
		RD::VertexFormatID vertex_format = 0;
		RID index_array; // Null if the surface has no indices.
		Transform3D transform; // From the vertices as they are stored, to the world.
		Transform3D prev_transform;
	};

	// Its own textures are half the internal size, rounded up.
	struct Params : ScreenPassParams {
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
		RID last_frame; // The previous frame's lit color, any size. Only screen space rays need it.
		bool last_frame_valid = false;
		Span<MovingSurface> moving; // May be empty, and the two textures null then.
		RID motion; // RGBA16F, sampled and drawn to.
		RID motion_depth; // D32F, drawn to.
	};

private:
	// Matches Params in ray_tracing_gather.glsl (std140).
	struct UBO {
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
		uint32_t screen_space;
		uint32_t last_frame_valid;
		uint32_t motion_valid;
		uint32_t pad[3];
	};
	static_assert(sizeof(UBO) == 384);

	struct MotionPushConstant {
		float to_view[12];
		float to_prev_view[12];
	};

	struct BlurPushConstant {
		float min_radius;
		float frames_falloff;
		float rotation;
		float pad;
	};

	enum Mode {
		MODE_TRACE_SCENE, // Only compiled where ray queries work.
		MODE_TRACE_SCREEN,
		MODE_TEMPORAL,
		MODE_BLUR,
		MODE_RESOLVE,
		MODE_MAX,
	};

	RayTracingGatherShaderRD shader;
	RID shader_version;
	PipelineDeferredRD pipelines[MODE_MAX];
	RID ubo;

	RayTracingGatherMotionShaderRD motion_shader;
	RID motion_shader_version;
	PipelineCacheRD motion_pipelines; // One for each vertex format.
	RID motion_ubo;

	void _draw_motion(const Params &p_params);

public:
	// The projection that draws what p_projection shows on p_size pixels into the gather's pixels, each of which stands for the
	// first of its 2x2 pixels and not for their middle.
	static Projection get_gather_projection(const Projection &p_projection, const Size2i &p_size);

	// p_scene_defines are those of RayTracingScene.
	void init(const String &p_scene_defines, bool p_ray_queries);
	void free();

	// Traces p_scene's current scenario, or the depth buffer if p_scene is null.
	void process(const Params &p_params, const ProbeVolumeUniforms &p_probe_volumes, const RayTracingScene *p_scene);
};

} // namespace RendererRD
