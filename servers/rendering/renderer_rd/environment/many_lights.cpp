/**************************************************************************/
/*  many_lights.cpp                                                       */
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

#include "many_lights.h"

#include "servers/rendering/renderer_rd/environment/ray_tracing_scene.h"
#include "servers/rendering/renderer_rd/storage_rd/light_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererRD;

void ManyLights::init(const String &p_scene_defines) {
	Vector<String> modes;
	modes.push_back("\n#define MODE_TILES\n");
	modes.push_back("\n#define MODE_TRACE\n");
	modes.push_back("\n#define MODE_TEMPORAL\n");
	modes.push_back("\n#define MODE_FILTER\n");
	modes.push_back("\n#define MODE_RESOLVE\n");
	shader.initialize(modes, p_scene_defines + "\n#define MAX_DIRECTIONAL_LIGHT_DATA_STRUCTS " + itos(RendererSceneRender::MAX_DIRECTIONAL_LIGHTS) + "\n");
	shader_version = shader.version_create();
	for (int i = 0; i < MODE_MAX; i++) {
		pipelines[i].create_compute_pipeline(shader.version_get_shader(shader_version, i));
	}
	ubo = RD::get_singleton()->uniform_buffer_create(sizeof(UBO));
}

void ManyLights::free() {
	if (shader_version.is_null()) {
		return;
	}
	for (PipelineDeferredRD &pipeline : pipelines) {
		pipeline.free();
	}
	shader.version_free(shader_version);
	shader_version = RID();
	RD::get_singleton()->free_rid(ubo);
	ubo = RID();
}

void ManyLights::process(const Params &p_params, const RayTracingScene &p_scene) {
	RenderingDevice *rd = RD::get_singleton();

	UBO data = {};
	p_params.fill_ubo(data);
	data.samples = p_params.samples;
	data.cluster_shift = Math::get_shift_from_power_of_2(p_params.cluster_size);
	data.max_cluster_element_count_div_32 = p_params.max_cluster_elements / 32;
	data.cluster_width = Math::division_round_up((uint32_t)p_params.size.x, p_params.cluster_size);
	data.cluster_type_size = data.cluster_width * Math::division_round_up((uint32_t)p_params.size.y, p_params.cluster_size) * (data.max_cluster_element_count_div_32 + 32);
	data.z_far = p_params.z_far;
	data.denoise = p_params.denoise ? 1 : 0;
	rd->buffer_update(ubo, 0, sizeof(UBO), &data);
	rd->texture_clear(p_params.hits, Color(0, 0, 0, 0), 0, 1, 0, 1);

	UniformSetCacheRD *cache = UniformSetCacheRD::get_singleton();
	MaterialStorage *material_storage = MaterialStorage::get_singleton();
	const RID nearest = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID linear = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID linear_mipmaps = material_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR_WITH_MIPMAPS, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const auto input = [&](int p_binding, RID p_texture) {
		return RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, p_binding, Vector<RID>{ nearest, p_texture });
	};
	const auto output = [](int p_binding, RID p_texture) {
		return RD::Uniform(RD::UNIFORM_TYPE_IMAGE, p_binding, p_texture);
	};
	const RD::Uniform u_depth = input(0, p_params.depth);
	const RD::Uniform u_normal_roughness = input(1, p_params.normal_roughness);
	const RD::Uniform u_params(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 2, ubo);

	rd->draw_command_begin_label("Many Lights");
	RD::ComputeListID compute_list = rd->compute_list_begin();
	const auto bind_pipeline = [&](Mode p_mode) {
		rd->compute_list_bind_compute_pipeline(compute_list, pipelines[p_mode].get_rid());
		return shader.version_get_shader(shader_version, p_mode);
	};

	{
		const RID mode_shader = bind_pipeline(MODE_TILES);
		const Size2i tiles = get_tile_count(p_params.size);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(mode_shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.prev_hits), input(4, p_params.prev_seen), output(5, p_params.seen)), 0);
		rd->compute_list_dispatch_threads(compute_list, tiles.x, tiles.y, 1);
		rd->compute_list_add_barrier(compute_list);
	}
	{
		const RID mode_shader = bind_pipeline(MODE_TRACE);
		LightStorage *light_storage = LightStorage::get_singleton();
		TextureStorage *texture_storage = TextureStorage::get_singleton();
		LocalVector<RD::Uniform> scene_uniforms;
		for (const RD::Uniform &u : p_scene.get_scene_uniforms(false)) {
			scene_uniforms.push_back(u);
		}
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache_vec(mode_shader, 0, scene_uniforms), 0);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(mode_shader, 1, u_depth, u_normal_roughness, u_params, RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, light_storage->get_omni_light_buffer()), RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 4, light_storage->get_spot_light_buffer()), RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 5, light_storage->get_area_light_buffer()), RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 6, p_params.cluster_buffer), RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 7, Vector<RID>{ linear, p_params.ltc_lut1 }), RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 8, Vector<RID>{ linear, p_params.ltc_lut2 }), RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 9, texture_storage->area_light_atlas_get_texture()), RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 10, texture_storage->decal_atlas_get_texture_srgb()), RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 11, linear_mipmaps), input(12, p_params.seen), output(13, p_params.hits), output(14, p_params.diffuse), output(15, p_params.specular), output(16, p_params.ratio_diffuse[0]), output(17, p_params.ratio_specular[0]), output(18, p_params.lambert)), 1);
		rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
		rd->compute_list_add_barrier(compute_list);
	}

	int result = 0;
	if (p_params.denoise) {
		const RID temporal_shader = bind_pipeline(MODE_TEMPORAL);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(temporal_shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.ratio_diffuse[0]), input(4, p_params.ratio_specular[0]), input(5, p_params.prev_history_diffuse), input(6, p_params.prev_history_specular), input(7, p_params.prev_guide), output(8, p_params.history_diffuse), output(9, p_params.history_specular), output(10, p_params.guide), output(11, p_params.ratio_diffuse[1]), output(12, p_params.ratio_specular[1])), 0);
		rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
		rd->compute_list_add_barrier(compute_list);
		result = 1;

		const RID filter_shader = bind_pipeline(MODE_FILTER);
		for (int i = 0; i < FILTER_PASSES; i++) {
			FilterPushConstant push_constant = {};
			push_constant.step_size = 1 << i;
			rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(filter_shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.ratio_diffuse[result]), input(4, p_params.ratio_specular[result]), output(5, p_params.ratio_diffuse[result ^ 1]), output(6, p_params.ratio_specular[result ^ 1])), 0);
			rd->compute_list_set_push_constant(compute_list, &push_constant, sizeof(FilterPushConstant));
			rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
			rd->compute_list_add_barrier(compute_list);
			result ^= 1;
		}
	}
	{
		const RID mode_shader = bind_pipeline(MODE_RESOLVE);
		rd->compute_list_bind_uniform_set(compute_list, cache->get_cache(mode_shader, 0, u_depth, u_normal_roughness, u_params, input(3, p_params.ratio_diffuse[result]), input(4, p_params.ratio_specular[result]), output(5, p_params.diffuse), output(6, p_params.specular), output(7, p_params.lambert)), 0);
		rd->compute_list_dispatch_threads(compute_list, p_params.size.x, p_params.size.y, 1);
	}

	rd->compute_list_end();
	rd->draw_command_end_label();
}
