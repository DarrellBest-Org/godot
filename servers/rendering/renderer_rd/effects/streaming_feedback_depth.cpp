/**************************************************************************/
/*  streaming_feedback_depth.cpp                                          */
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

#include "streaming_feedback_depth.h"

#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererRD;

StreamingFeedbackDepth::StreamingFeedbackDepth() {
	Vector<String> modes;
	modes.push_back("\n");
	modes.push_back("\n#define MODE_MSAA\n");
	shader.initialize(modes);
	shader_version = shader.version_create();

	RD::PipelineDepthStencilState depth_state;
	depth_state.enable_depth_test = true;
	depth_state.enable_depth_write = true;
	depth_state.depth_compare_operator = RD::COMPARE_OP_ALWAYS;
	for (int i = 0; i < MODE_MAX; i++) {
		pipelines[i].setup(shader.version_get_shader(shader_version, i), RD::RENDER_PRIMITIVE_TRIANGLES, RD::PipelineRasterizationState(), RD::PipelineMultisampleState(), depth_state, RD::PipelineColorBlendState(), 0);
	}
}

StreamingFeedbackDepth::~StreamingFeedbackDepth() {
	for (int i = 0; i < MODE_MAX; i++) {
		pipelines[i].clear();
	}
	shader.version_free(shader_version);
}

void StreamingFeedbackDepth::draw(RID p_source_depth, bool p_msaa, RID p_dest_framebuffer, const Size2i &p_source_size, const Size2i &p_dest_size, const Vector2 &p_offset) {
	const Mode mode = p_msaa ? MODE_MSAA : MODE_SINGLE_SAMPLE;
	RID shader_rd = shader.version_get_shader(shader_version, mode);
	ERR_FAIL_COND(shader_rd.is_null());

	PushConstant push_constant = {};
	push_constant.scale[0] = float(p_source_size.x) / p_dest_size.x;
	push_constant.scale[1] = float(p_source_size.y) / p_dest_size.y;
	push_constant.offset[0] = p_offset.x;
	push_constant.offset[1] = p_offset.y;
	push_constant.last_pixel[0] = p_source_size.x - 1;
	push_constant.last_pixel[1] = p_source_size.y - 1;

	const RID sampler = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RD::Uniform source_depth(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, Vector<RID>({ sampler, p_source_depth }));

	RD::DrawListID draw_list = RD::get_singleton()->draw_list_begin(p_dest_framebuffer, RD::DRAW_IGNORE_DEPTH);
	RD::get_singleton()->draw_list_bind_render_pipeline(draw_list, pipelines[mode].get_render_pipeline(RD::INVALID_ID, RD::get_singleton()->framebuffer_get_format(p_dest_framebuffer)));
	RD::get_singleton()->draw_list_bind_uniform_set(draw_list, UniformSetCacheRD::get_singleton()->get_cache(shader_rd, 0, source_depth), 0);
	RD::get_singleton()->draw_list_set_push_constant(draw_list, &push_constant, sizeof(PushConstant));
	RD::get_singleton()->draw_list_draw(draw_list, false, 1u, 3u);
	RD::get_singleton()->draw_list_end();
}
