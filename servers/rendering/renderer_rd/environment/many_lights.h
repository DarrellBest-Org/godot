/**************************************************************************/
/*  many_lights.h                                                         */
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

#include "servers/rendering/renderer_rd/environment/screen_pass_params.h"
#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/shaders/environment/ray_tracing_many_lights.glsl.gen.h"

namespace RendererRD {

class RayTracingScene;

// Lights opaque surfaces from any number of omni, spot and area lights with a fixed number of shadow rays per pixel
// (R16): each pixel picks a few of the lights around it, and the result is denoised over time and space. Which lights
// take part is up to LightStorage::light_can_be_sampled().
class ManyLights {
public:
	static constexpr int TILE_SIZE = 8; // Matches ray_tracing_many_lights.glsl.
	static constexpr int FILTER_PASSES = 3;

	// Textures are of the internal size and RGBA16F storage, unless noted.
	struct Params : ScreenPassParams {
		uint32_t samples = 2;
		bool denoise = true;
		float z_far = 0.0;

		RID cluster_buffer;
		uint32_t cluster_size = 0;
		uint32_t max_cluster_elements = 0;
		RID ltc_lut1;
		RID ltc_lut2;

		RID diffuse; // The result: light without the albedo, a: visibility for materials with a light model of their own.
		RID lambert; // The result: the diffuse light for materials with the Lambert model.
		RID specular; // The result: light without Fresnel, a: weight of f90 against f0.
		RID ratio_diffuse[2];
		RID ratio_specular[2];

		RID history_diffuse;
		RID prev_history_diffuse;
		RID history_specular;
		RID prev_history_specular;
		RID guide;
		RID prev_guide;

		// One texel per tile, RGBA32UI.
		RID seen;
		RID prev_seen;
		// Four texels per tile, R32UI with atomics.
		RID hits;
		RID prev_hits;
	};

private:
	// Matches Params in ray_tracing_many_lights.glsl (std140).
	struct UBO {
		float projection[16];
		float inv_projection[16];
		float cam_to_world[16];
		float view_to_prev_view[16];
		float prev_projection[16];
		int32_t size[2];
		uint32_t frame;
		uint32_t orthogonal;
		float pixel_size;
		float lod_threshold;
		uint32_t history_valid;
		uint32_t samples;
		uint32_t cluster_shift;
		uint32_t cluster_width;
		uint32_t cluster_type_size;
		uint32_t max_cluster_element_count_div_32;
		float z_far;
		uint32_t denoise;
		uint32_t pad[2];
	};
	static_assert(sizeof(UBO) == 384);

	struct FilterPushConstant {
		int32_t step_size;
		uint32_t pad[3];
	};

	enum Mode {
		MODE_TILES,
		MODE_TRACE,
		MODE_TEMPORAL,
		MODE_FILTER,
		MODE_RESOLVE,
		MODE_MAX,
	};

	RayTracingManyLightsShaderRD shader;
	RID shader_version;
	PipelineDeferredRD pipelines[MODE_MAX];
	RID ubo;

public:
	static Size2i get_tile_count(const Size2i &p_size) { return (p_size + Size2i(TILE_SIZE - 1, TILE_SIZE - 1)) / TILE_SIZE; }

	// Needs ray queries. p_scene_defines are those of RayTracingScene.
	void init(const String &p_scene_defines);
	void free();

	void process(const Params &p_params, const RayTracingScene &p_scene);
};

} // namespace RendererRD
