/**************************************************************************/
/*  streaming_feedback_depth.h                                            */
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

#include "servers/rendering/renderer_rd/pipeline_cache_rd.h"
#include "servers/rendering/renderer_rd/shaders/effects/streaming_feedback_depth.glsl.gen.h"

namespace RendererRD {

// Fills the small depth buffer of the texture streaming feedback pass from the depth buffer of the view, so that the pass
// only shades what is visible, without having to draw what hides the rest.
class StreamingFeedbackDepth {
	struct PushConstant {
		float scale[2];
		float offset[2];
		int32_t last_pixel[2];
		uint32_t pad[2];
	};

	enum Mode {
		MODE_SINGLE_SAMPLE,
		MODE_MSAA,
		MODE_MAX
	};

	StreamingFeedbackDepthShaderRD shader;
	RID shader_version;
	PipelineCacheRD pipelines[MODE_MAX];

public:
	StreamingFeedbackDepth();
	~StreamingFeedbackDepth();

	// p_offset is how far the pass moves the picture, in its own pixels.
	void draw(RID p_source_depth, bool p_msaa, RID p_dest_framebuffer, const Size2i &p_source_size, const Size2i &p_dest_size, const Vector2 &p_offset);
};

} // namespace RendererRD
