/**************************************************************************/
/*  final_gather.cpp                                                      */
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

#include "final_gather.h"

#include "servers/rendering/renderer_rd/environment/probe_gi.h"
#include "servers/rendering/renderer_rd/environment/ray_tracing_scene.h"
#include "servers/rendering/renderer_rd/framebuffer_cache_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererRD;

void FinalGather::init(const String &p_scene_defines, bool p_ray_queries) {
	Vector<String> modes;
	modes.push_back("\n#define MODE_TRACE\n#define TRACE_SCENE\n");
	modes.push_back("\n#define MODE_TRACE\n#define TRACE_SCREEN\n");
	modes.push_back("\n#define MODE_TEMPORAL\n");
	modes.push_back("\n#define MODE_BLUR\n");
	modes.push_back("\n#define MODE_RESOLVE\n");
	shader.initialize(modes, p_scene_defines);
	shader.set_variant_enabled(MODE_TRACE_SCENE, p_ray_queries);
	shader_version = shader.version_create();
	for (int i = 0; i < MODE_MAX; i++) {
		if (shader.is_variant_enabled(i)) {
			pipelines[i].create_compute_pipeline(shader.version_get_shader(shader_version, i));
		}
	}
	ubo = RD::get_singleton()->uniform_buffer_create(sizeof(UBO));

	motion_shader.initialize({ "\n" });
	motion_shader_version = motion_shader.version_create();
	RD::PipelineDepthStencilState depth_state;
	depth_state.enable_depth_test = true;
	depth_state.enable_depth_write = true;
	depth_state.depth_compare_operator = RD::COMPARE_OP_GREATER_OR_EQUAL;
	motion_pipelines.setup(motion_shader.version_get_shader(motion_shader_version, 0), RD::RENDER_PRIMITIVE_TRIANGLES, RD::PipelineRasterizationState(), RD::PipelineMultisampleState(), depth_state, RD::PipelineColorBlendState::create_disabled());
	motion_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(float) * 16);
}

void FinalGather::free() {
	for (PipelineDeferredRD &pipeline : pipelines) {
		pipeline.free();
	}
	if (shader_version.is_valid()) {
		shader.version_free(shader_version);
		shader_version = RID();
	}
	motion_pipelines.clear();
	if (motion_shader_version.is_valid()) {
		motion_shader.version_free(motion_shader_version);
		motion_shader_version = RID();
	}
	for (RID *buffer : { &ubo, &motion_ubo }) {
		if (buffer->is_valid()) {
			RD::get_singleton()->free_rid(*buffer);
			*buffer = RID();
		}
	}
}

Projection FinalGather::get_gather_projection(const Projection &p_projection, const Size2i &p_size) {
	// Pixel x of the gather has its center at x + 0.5 and shows what is at 2 * x + 0.5 in the full picture.
	const Size2 gather_size = (p_size + Size2i(1, 1)) / 2;
	const Vector2 scale = Size2(p_size) / (gather_size * 2.0);
	const Vector2 offset = scale + Vector2(0.5, 0.5) / gather_size - Vector2(1.0, 1.0);
	Projection fit;
	fit.columns[0][0] = scale.x;
	fit.columns[1][1] = scale.y;
	fit.columns[3][0] = offset.x;
	fit.columns[3][1] = offset.y;
	return fit * p_projection;
}

void FinalGather::_draw_motion(const Params &p_params) {
	RenderingDevice *rd = RD::get_singleton();
	float projection[16];
	MaterialStorage::store_camera(get_gather_projection(p_params.projection, p_params.size), projection);
	rd->buffer_update(motion_ubo, 0, sizeof(projection), projection);

	const RID framebuffer = FramebufferCacheRD::get_singleton()->get_cache(p_params.motion, p_params.motion_depth);
	const RD::FramebufferFormatID framebuffer_format = rd->framebuffer_get_format(framebuffer);
	const RID motion_shader_rd = motion_shader.version_get_shader(motion_shader_version, 0);
	const Transform3D to_view = p_params.cam_transform.affine_inverse();
	const Transform3D to_prev_view = p_params.prev_cam_transform.affine_inverse();

	RD::DrawListID draw_list = rd->draw_list_begin(framebuffer, RD::DRAW_CLEAR_ALL, { Color(0, 0, 0, 0) }, 0.0f);
	RID pipeline;
	for (const MovingSurface &surface : p_params.moving) {
		const RID surface_pipeline = motion_pipelines.get_render_pipeline(surface.vertex_format, framebuffer_format);
		if (surface_pipeline != pipeline) {
			pipeline = surface_pipeline;
			rd->draw_list_bind_render_pipeline(draw_list, pipeline);
			rd->draw_list_bind_uniform_set(draw_list, UniformSetCacheRD::get_singleton()->get_cache(motion_shader_rd, 0, RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, motion_ubo)), 0);
		}
		rd->draw_list_bind_vertex_array(draw_list, surface.vertex_array);
		if (surface.index_array.is_valid()) {
			rd->draw_list_bind_index_array(draw_list, surface.index_array);
		}
		MotionPushConstant push_constant;
		MaterialStorage::store_transform_transposed_3x4(to_view * surface.transform, push_constant.to_view);
		MaterialStorage::store_transform_transposed_3x4(to_prev_view * surface.prev_transform, push_constant.to_prev_view);
		rd->draw_list_set_push_constant(draw_list, &push_constant, sizeof(MotionPushConstant));
		rd->draw_list_draw(draw_list, surface.index_array.is_valid());
	}
	rd->draw_list_end();
}

void FinalGather::process(const Params &p_params, const ProbeVolumeUniforms &p_probe_volumes, const RayTracingScene *p_scene) {
	RenderingDevice *rd = RD::get_singleton();

	const Size2i gather_size = (p_params.size + Size2i(1, 1)) / 2;
	UBO data = {};
	p_params.fill_ubo(data);
	data.gather_size[0] = gather_size.x;
	data.gather_size[1] = gather_size.y;
	data.output_shift = p_params.ambient_half_size ? 1 : 0;
	data.screen_space = p_scene ? 0 : 1;
	data.last_frame_valid = p_params.last_frame_valid ? 1 : 0;
	const bool motion_valid = p_params.history_valid && !p_params.moving.is_empty();
	data.motion_valid = motion_valid ? 1 : 0;
	rd->buffer_update(ubo, 0, sizeof(UBO), &data);

	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	const RID nearest = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID linear = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const auto input = [&](int p_binding, RID p_texture) {
		return RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, p_binding, Vector<RID>{ nearest, p_texture });
	};
	const auto output = [](int p_binding, RID p_texture) {
		return RD::Uniform(RD::UNIFORM_TYPE_IMAGE, p_binding, p_texture);
	};
	const RD::Uniform u_depth = input(0, p_params.depth);
	const RD::Uniform u_normal_roughness = input(1, p_params.normal_roughness);
	const RD::Uniform u_params(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 2, ubo);

	rd->draw_command_begin_label("Final Gather");
	if (motion_valid) {
		_draw_motion(p_params);
	}
	RD::ComputeListID compute_list = rd->compute_list_begin();
	const auto bind_pipeline = [&](Mode p_mode) {
		rd->compute_list_bind_compute_pipeline(compute_list, pipelines[p_mode].get_rid());
		return shader.version_get_shader(shader_version, p_mode);
	};

	{
		const RID trace_shader = bind_pipeline(p_scene ? MODE_TRACE_SCENE : MODE_TRACE_SCREEN);
		LocalVector<RD::Uniform> scene_uniforms;
		for (const RD::Uniform &u : p_scene ? p_scene->get_scene_uniforms() : p_probe_volumes.get_uniforms()) {
			scene_uniforms.push_back(u);
		}
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache_vec(trace_shader, 0, scene_uniforms), 0);
		if (p_scene) {
			rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(trace_shader, 1, u_depth, u_normal_roughness, u_params, output(3, p_params.trace)), 1);
		} else {
			const RD::Uniform u_last_frame(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 4, Vector<RID>{ linear, p_params.last_frame });
			rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(trace_shader, 1, u_depth, u_normal_roughness, u_params, output(3, p_params.trace), u_last_frame, input(5, p_params.prev_guide), input(6, p_params.prev_history)), 1);
		}
		rd->compute_list_dispatch_threads(compute_list, gather_size.x, gather_size.y, 1);
		rd->compute_list_add_barrier(compute_list);
	}
	{
		const RID temporal_shader = bind_pipeline(MODE_TEMPORAL);
		const RID motion = motion_valid ? p_params.motion : TextureStorage::get_singleton()->texture_rd_get_default(TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(temporal_shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.trace), input(4, p_params.prev_history), input(5, p_params.prev_guide), input(6, p_params.prev_stats), output(7, p_params.accumulated), output(8, p_params.guide), output(9, p_params.stats), input(10, motion)), 0);
		rd->compute_list_dispatch_threads(compute_list, gather_size.x, gather_size.y, 1);
		rd->compute_list_add_barrier(compute_list);
	}
	{
		// The first pass is part of the history, so it repeats every frame and adds up: it has to fade out as the frames do its
		// work. The second only cleans up what is shown.
		const RID blur_shader = bind_pipeline(MODE_BLUR);
		const RID sources[2] = { p_params.accumulated, p_params.history };
		const RID targets[2] = { p_params.history, p_params.filtered };
		for (int i = 0; i < 2; i++) {
			BlurPushConstant push_constant = {};
			push_constant.min_radius = i == 0 ? 0.0f : 2.0f;
			push_constant.frames_falloff = i == 0 ? 1.0f : 0.05f;
			push_constant.rotation = Math::fmod(p_params.frame * 0.618034f + i * 0.5f, 1.0f);
			rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(blur_shader, 0, u_depth, u_normal_roughness, u_params, input(3, sources[i]), input(4, p_params.guide), output(5, targets[i])), 0);
			rd->compute_list_set_push_constant(compute_list, &push_constant, sizeof(BlurPushConstant));
			rd->compute_list_dispatch_threads(compute_list, gather_size.x, gather_size.y, 1);
			rd->compute_list_add_barrier(compute_list);
		}
	}
	{
		const RID resolve_shader = bind_pipeline(MODE_RESOLVE);
		const Size2i ambient_size = p_params.ambient_half_size ? p_params.size / 2 : p_params.size;
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(resolve_shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.filtered), output(4, p_params.ambient)), 0);
		rd->compute_list_dispatch_threads(compute_list, ambient_size.x, ambient_size.y, 1);
	}

	rd->compute_list_end();
	rd->draw_command_end_label();
}
