// Geometry clipmap height-field terrain shader (`AaaTerrain`).
//
// Vertex stage:
//   - Draws nested rings of one shared patch mesh (`MultiMeshInstance3D`, `INSTANCE_CUSTOM = (px, pz, step, morph)`).
//   - Snapped to each level's coarse grid so vertices never swim; XZ-morphed over `[3.1 * P_l, 3.9 * P_l]` so ring
//     seams collapse onto the exact coarser triangles with zero cracks and zero popping.
//   - Samples tile heights from a pooled `Texture2DArray` via `page_table` (manual 4-tap bilinear on `FORMAT_RF` for
//     exact match to CPU `height_at` on every Vulkan driver), falling back to `overview_height` for unloaded far tiles.
//
// Fragment stage:
//   - Discards masked holes (`hole > 0.5`).
//   - Reconstructs world normals from tile normal maps (or `overview_normal`).
//   - Blends up to 8 material layers with height-aware blending, triplanar projection on steep ground, and dual-scale
//     rotated anti-tiling + macro variation in the distance.
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back;

group_uniforms terrain;
uniform vec2 terrain_origin = vec2(0.0, 0.0);
uniform vec2 terrain_size = vec2(4096.0, 4096.0);
uniform ivec2 grid_size = ivec2(32, 32);
uniform int tile_cells = 128;
uniform int patch_cells = 8;
uniform float cell_size = 1.0;
uniform vec2 camera_local_xz = vec2(0.0, 0.0);

group_uniforms maps;
uniform sampler2D page_table : filter_nearest, repeat_disable;
uniform sampler2DArray height_array : filter_nearest, repeat_disable;
uniform sampler2DArray normal_hole_array : filter_linear, repeat_disable;
uniform sampler2DArray weight_a_array : filter_linear, repeat_disable;
uniform sampler2DArray weight_b_array : filter_linear, repeat_disable;

uniform sampler2D overview_height : filter_nearest, repeat_disable;
uniform sampler2D overview_normal_hole : filter_linear, repeat_disable;
uniform sampler2D overview_weight_a : filter_linear, repeat_disable;
uniform sampler2D overview_weight_b : filter_linear, repeat_disable;
uniform int overview_cells = 256;

group_uniforms materials;
uniform sampler2DArray layer_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
// R = micro height [0, 1] for height-aware blending, G = roughness [0, 1], BA = unused/detail.
uniform sampler2DArray layer_detail : filter_linear_mipmap_anisotropic, repeat_enable;
uniform vec4 layer_uv_scales_a = vec4(6.0, 5.0, 4.0, 8.0);
uniform vec4 layer_uv_scales_b = vec4(7.0, 6.0, 10.0, 5.0);
uniform vec4 layer_tint_0 : source_color = vec4(1.0);
uniform vec4 layer_tint_1 : source_color = vec4(1.0);
uniform vec4 layer_tint_2 : source_color = vec4(1.0);
uniform vec4 layer_tint_3 : source_color = vec4(1.0);
uniform vec4 layer_tint_4 : source_color = vec4(1.0);
uniform vec4 layer_tint_5 : source_color = vec4(1.0);
uniform vec4 layer_tint_6 : source_color = vec4(1.0);
uniform vec4 layer_tint_7 : source_color = vec4(1.0);
uniform float height_blend_strength : hint_range(0.0, 1.0) = 0.45;
uniform float height_blend_depth : hint_range(0.02, 0.5) = 0.16;
uniform float triplanar_min_ny : hint_range(0.0, 0.99) = 0.65;
uniform float triplanar_max_ny : hint_range(0.01, 1.0) = 0.85;
uniform float far_blend_start = 25.0;
uniform float far_blend_end = 180.0;
uniform float macro_variation : hint_range(0.0, 0.35) = 0.12;

varying vec3 v_local_pos;
varying float v_cam_dist;

float bilerp_layer(int layer, vec2 cell_pos, int cells) {
	vec2 p = clamp(cell_pos, vec2(0.0), vec2(float(cells)));
	ivec2 p0 = min(ivec2(floor(p)), ivec2(cells - 1));
	ivec2 p1 = p0 + ivec2(1);
	vec2 f = p - vec2(p0);
	float h00 = texelFetch(height_array, ivec3(p0.x, p0.y, layer), 0).r;
	float h10 = texelFetch(height_array, ivec3(p1.x, p0.y, layer), 0).r;
	float h01 = texelFetch(height_array, ivec3(p0.x, p1.y, layer), 0).r;
	float h11 = texelFetch(height_array, ivec3(p1.x, p1.y, layer), 0).r;
	return mix(mix(h00, h10, f.x), mix(h01, h11, f.x), f.y);
}

float bilerp_overview(vec2 world_rel) {
	vec2 p = clamp(world_rel * float(overview_cells), vec2(0.0), vec2(float(overview_cells)));
	ivec2 p0 = min(ivec2(floor(p)), ivec2(overview_cells - 1));
	ivec2 p1 = p0 + ivec2(1);
	vec2 f = p - vec2(p0);
	float h00 = texelFetch(overview_height, ivec2(p0.x, p0.y), 0).r;
	float h10 = texelFetch(overview_height, ivec2(p1.x, p0.y), 0).r;
	float h01 = texelFetch(overview_height, ivec2(p0.x, p1.y), 0).r;
	float h11 = texelFetch(overview_height, ivec2(p1.x, p1.y), 0).r;
	return mix(mix(h00, h10, f.x), mix(h01, h11, f.x), f.y);
}

float sample_terrain_height(vec2 xz) {
	float tile_world = float(tile_cells) * cell_size;
	vec2 rel = (xz - terrain_origin) / tile_world;
	vec2 tile_f = clamp(floor(rel), vec2(0.0), vec2(grid_size - ivec2(1)));
	ivec2 tile_ij = ivec2(tile_f);
	int slot = int(round(texelFetch(page_table, tile_ij, 0).r));
	if (slot > 0) {
		vec2 cell_pos = (rel - tile_f) * float(tile_cells);
		return bilerp_layer(slot, cell_pos, tile_cells);
	}
	vec2 world_rel = clamp((xz - terrain_origin) / terrain_size, vec2(0.0), vec2(1.0));
	return bilerp_overview(world_rel);
}

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float value_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(hash21(i), hash21(i + vec2(1.0, 0.0)), u.x),
		mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x),
		u.y
	);
}

void sample_layer_planar(int layer, vec2 xz, float uv_scale, float far_t, out vec3 alb, out vec2 hr) {
	vec2 uv_near = xz / uv_scale;
	// 37-degree rotation + non-harmonic ratio (0.23) breaks distant periodic tiling.
	mat2 rot = mat2(vec2(0.7986355, -0.6018150), vec2(0.6018150, 0.7986355));
	vec2 uv_far = (rot * xz) / (uv_scale / 0.23) + vec2(0.37, 0.71);
	float lf = float(layer);
	vec3 a0 = texture(layer_albedo, vec3(uv_near, lf)).rgb;
	vec2 d0 = texture(layer_detail, vec3(uv_near, lf)).rg;
	if (far_t > 0.01) {
		vec3 a1 = texture(layer_albedo, vec3(uv_far, lf)).rgb;
		vec2 d1 = texture(layer_detail, vec3(uv_far, lf)).rg;
		alb = mix(a0, a1, far_t);
		hr = mix(d0, d1, far_t);
	} else {
		alb = a0;
		hr = d0;
	}
}

void sample_layer_surface(int layer, vec3 pos, vec3 nrm, float uv_scale, float far_t, float planar_w, out vec3 alb, out vec2 hr) {
	vec3 a_xz;
	vec2 d_xz;
	sample_layer_planar(layer, pos.xz, uv_scale, far_t, a_xz, d_xz);
	if (planar_w >= 0.999) {
		alb = a_xz;
		hr = d_xz;
		return;
	}
	vec3 tw = pow(abs(nrm), vec3(4.0));
	tw /= max(tw.x + tw.y + tw.z, 1e-5);
	float lf = float(layer);
	vec3 a_x = texture(layer_albedo, vec3(pos.zy / uv_scale, lf)).rgb;
	vec2 d_x = texture(layer_detail, vec3(pos.zy / uv_scale, lf)).rg;
	vec3 a_z = texture(layer_albedo, vec3(pos.xy / uv_scale, lf)).rgb;
	vec2 d_z = texture(layer_detail, vec3(pos.xy / uv_scale, lf)).rg;
	vec3 a_tri = a_x * tw.x + a_xz * tw.y + a_z * tw.z;
	vec2 d_tri = d_x * tw.x + d_xz * tw.y + d_z * tw.z;
	alb = mix(a_tri, a_xz, planar_w);
	hr = mix(d_tri, d_xz, planar_w);
}

void vertex() {
	float step_m = INSTANCE_CUSTOM.z;
	vec2 local_xz = INSTANCE_CUSTOM.xy + VERTEX.xz * step_m;
	vec2 grid_idx = round((local_xz - terrain_origin) / step_m);
	vec2 parity = grid_idx - 2.0 * floor(grid_idx * 0.5);
	float patch_world = step_m * float(patch_cells);
	vec2 d_vec = abs(local_xz - camera_local_xz);
	float cheb = max(d_vec.x, d_vec.y);
	float m_start = 3.1 * patch_world;
	float m_end = 3.9 * patch_world;
	float alpha = clamp((cheb - m_start) / (m_end - m_start), 0.0, 1.0) * INSTANCE_CUSTOM.w;
	vec2 morphed_xz = clamp(local_xz - alpha * parity * step_m, terrain_origin, terrain_origin + terrain_size);
	float h = sample_terrain_height(morphed_xz);
	VERTEX = vec3(morphed_xz.x, h, morphed_xz.y);
	v_local_pos = VERTEX;
	v_cam_dist = length(morphed_xz - camera_local_xz);
}

void fragment() {
	float tile_world = float(tile_cells) * cell_size;
	vec2 rel = (v_local_pos.xz - terrain_origin) / tile_world;
	vec2 tile_f = clamp(floor(rel), vec2(0.0), vec2(grid_size - ivec2(1)));
	ivec2 tile_ij = ivec2(tile_f);
	int slot = int(round(texelFetch(page_table, tile_ij, 0).r));

	vec4 nh;
	vec4 wa;
	vec4 wb;
	if (slot > 0) {
		vec2 local_t = clamp(rel - tile_f, vec2(0.0), vec2(1.0));
		vec2 tile_uv = (local_t * float(tile_cells) + 0.5) / float(tile_cells + 1);
		float sf = float(slot);
		nh = texture(normal_hole_array, vec3(tile_uv, sf));
		wa = texture(weight_a_array, vec3(tile_uv, sf));
		wb = texture(weight_b_array, vec3(tile_uv, sf));
	} else {
		vec2 world_rel = clamp((v_local_pos.xz - terrain_origin) / terrain_size, vec2(0.0), vec2(1.0));
		vec2 ov_uv = (world_rel * float(overview_cells) + 0.5) / float(overview_cells + 1);
		nh = texture(overview_normal_hole, ov_uv);
		wa = texture(overview_weight_a, ov_uv);
		wb = texture(overview_weight_b, ov_uv);
	}

	if (nh.a > 0.5) {
		discard;
	}

	vec2 nxz = nh.rg * 2.0 - 1.0;
	float ny = sqrt(max(1.0 - dot(nxz, nxz), 0.001));
	vec3 world_nrm = normalize(vec3(nxz.x, ny, nxz.y));
	NORMAL = normalize((VIEW_MATRIX * MODEL_MATRIX * vec4(world_nrm, 0.0)).xyz);

	float w[8];
	w[0] = wa.r; w[1] = wa.g; w[2] = wa.b; w[3] = wa.a;
	w[4] = wb.r; w[5] = wb.g; w[6] = wb.b; w[7] = wb.a;
	float scales[8];
	scales[0] = layer_uv_scales_a.x; scales[1] = layer_uv_scales_a.y;
	scales[2] = layer_uv_scales_a.z; scales[3] = layer_uv_scales_a.w;
	scales[4] = layer_uv_scales_b.x; scales[5] = layer_uv_scales_b.y;
	scales[6] = layer_uv_scales_b.z; scales[7] = layer_uv_scales_b.w;
	vec3 tints[8];
	tints[0] = layer_tint_0.rgb; tints[1] = layer_tint_1.rgb;
	tints[2] = layer_tint_2.rgb; tints[3] = layer_tint_3.rgb;
	tints[4] = layer_tint_4.rgb; tints[5] = layer_tint_5.rgb;
	tints[6] = layer_tint_6.rgb; tints[7] = layer_tint_7.rgb;

	float planar_w = smoothstep(triplanar_min_ny, triplanar_max_ny, world_nrm.y);
	float far_t = smoothstep(far_blend_start, far_blend_end, v_cam_dist);

	vec3 albs[8];
	float roughs[8];
	float scores[8];
	float max_score = -1.0;
	for (int k = 0; k < 8; k++) {
		if (w[k] > 0.005) {
			vec3 a;
			vec2 hr;
			sample_layer_surface(k, v_local_pos, world_nrm, scales[k], far_t, planar_w, a, hr);
			albs[k] = a * tints[k];
			roughs[k] = hr.y;
			scores[k] = w[k] + hr.x * height_blend_strength;
			max_score = max(max_score, scores[k]);
		} else {
			albs[k] = vec3(0.0);
			roughs[k] = 0.85;
			scores[k] = -1.0;
		}
	}

	vec3 final_albedo = vec3(0.0);
	float final_rough = 0.0;
	float sum_bw = 0.0;
	float cutoff = max_score - height_blend_depth;
	for (int k = 0; k < 8; k++) {
		if (scores[k] > cutoff) {
			float bw = scores[k] - cutoff;
			final_albedo += albs[k] * bw;
			final_rough += roughs[k] * bw;
			sum_bw += bw;
		}
	}
	if (sum_bw > 1e-5) {
		final_albedo /= sum_bw;
		final_rough /= sum_bw;
	} else {
		final_albedo = vec3(0.35, 0.38, 0.30);
		final_rough = 0.85;
	}

	float macro = (value_noise(v_local_pos.xz * 0.025) - 0.5) * 2.0 * macro_variation;
	ALBEDO = clamp(final_albedo * (1.0 + macro), vec3(0.01), vec3(1.0));
	ROUGHNESS = clamp(final_rough - macro * 0.25, 0.1, 1.0);
	METALLIC = 0.0;
}
