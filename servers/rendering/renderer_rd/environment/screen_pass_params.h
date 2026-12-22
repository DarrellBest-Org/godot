/**************************************************************************/
/*  screen_pass_params.h                                                  */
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

#include "core/math/projection.h"
#include "core/math/transform_3d.h"
#include "core/math/vector2i.h"
#include "core/templates/rid.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"

namespace RendererRD {

// One view, for the passes that start rays at visible surfaces and accumulate over frames.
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

	// Fills the members that the uniform blocks of these passes share (see ray_tracing_screen_inc.glsl).
	template <typename T>
	void fill_ubo(T &r_ubo) const {
		MaterialStorage::store_camera(projection, r_ubo.projection);
		MaterialStorage::store_camera(projection.inverse(), r_ubo.inv_projection);
		MaterialStorage::store_transform(cam_transform, r_ubo.cam_to_world);
		MaterialStorage::store_transform(prev_cam_transform.affine_inverse() * cam_transform, r_ubo.view_to_prev_view);
		MaterialStorage::store_camera(prev_projection, r_ubo.prev_projection);
		r_ubo.size[0] = size.x;
		r_ubo.size[1] = size.y;
		r_ubo.frame = frame;
		r_ubo.orthogonal = orthogonal ? 1 : 0;
		r_ubo.pixel_size = 2.0f / (Math::abs(projection.columns[1][1]) * size.y);
		r_ubo.lod_threshold = lod_threshold;
		r_ubo.history_valid = history_valid ? 1 : 0;
	}
};

} // namespace RendererRD
