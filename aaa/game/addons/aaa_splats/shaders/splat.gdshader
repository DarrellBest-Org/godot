shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_never, cull_disabled, shadows_disabled, skip_vertex_transform;
// 3D Gaussian splats (AaaSplatCloud): camera-facing 3-sigma quads projected through the perspective Jacobian,
// fetched from static attribute textures in back-to-front order via a double-buffered order texture.
//
// Coordinate frame: positions, rotations and spherical harmonics in the textures are already in Godot's node-local
// frame (+X right, +Y up, -Z forward), rotated at import time by aaa_platform/splats.py.
//
// Colour space: 3DGS spherical harmonics are trained in sRGB. We evaluate SH in sRGB (clamped >= 0) and convert the
// result to linear light with the IEC 61966-2-1 transfer function before writing ALBEDO, so splats match Godot's
// linear HDR framebuffer, tonemapping and ordinary meshes.

const int POS_WIDTH = 1024;
const int SH_PER_ROW = 256;
const float SIGMA_CUTOFF = 3.0;
const float SIGMA_CUTOFF_SQ = 9.0;

// Real spherical harmonic constants (Kerbl et al., SIGGRAPH 2023).
const float SH_C0 = 0.28209479177387814;
const float SH_C1 = 0.4886025119029199;
const float SH_C2_0 = 1.0925484305920792;
const float SH_C2_1 = -1.0925484305920792;
const float SH_C2_2 = 0.31539156525252005;
const float SH_C2_3 = -1.0925484305920792;
const float SH_C2_4 = 0.5462742152960396;
const float SH_C3_0 = -0.5900435899266435;
const float SH_C3_1 = 2.890611442640554;
const float SH_C3_2 = -0.4570457994644658;
const float SH_C3_3 = 0.3731763325901154;
const float SH_C3_4 = -0.4570457994644658;
const float SH_C3_5 = 1.445305721320277;
const float SH_C3_6 = -0.5900435899266435;

/** (x, y, z, opacity) in node-local metres and [0, 1], RGBA32F, 1024 splats per row. */
uniform sampler2D pos_tex : filter_nearest, repeat_disable;
/** Two RGBA16F texels per splat: (sx, sy, sz, qw) and (qx, qy, qz, 0), 2048 texels per row. */
uniform sampler2D scale_rot_tex : filter_nearest, repeat_disable;
/** Basis-major RGB SH packed in RGBA16F (1, 3, 7 or 12 texels/splat), 256 splats per row. */
uniform sampler2D sh_tex : filter_nearest, repeat_disable;
/** Back-to-front splat indices encoded as little-endian uint32 in RGBA8, 1024 indices per row. */
uniform sampler2D order_tex : filter_nearest, repeat_disable;
uniform int splat_count = 0;
uniform int sh_degree = 0;
uniform int sh_texels = 1;
/** Screen-space EWA low-pass variance in pixels squared (0.3 in Kerbl et al.). */
uniform float low_pass_variance = 0.3;

varying vec2 local_sigma;
varying flat vec3 splat_colour;
varying flat float splat_opacity;

mat3 quat_to_mat3(vec4 q) {
	float len_sq = dot(q, q);
	q = len_sq > 1e-12 ? q * inversesqrt(len_sq) : vec4(1.0, 0.0, 0.0, 0.0);
	float w = q.x;
	float x = q.y;
	float y = q.z;
	float z = q.w;
	vec3 c0 = vec3(1.0 - 2.0 * (y * y + z * z), 2.0 * (x * y + w * z), 2.0 * (x * z - w * y));
	vec3 c1 = vec3(2.0 * (x * y - w * z), 1.0 - 2.0 * (x * x + z * z), 2.0 * (y * z + w * x));
	vec3 c2 = vec3(2.0 * (x * z + w * y), 2.0 * (y * z - w * x), 1.0 - 2.0 * (x * x + y * y));
	return mat3(c0, c1, c2);
}

vec3 srgb_to_linear(vec3 c) {
	c = max(c, vec3(0.0));
	vec3 low = c / 12.92;
	vec3 high = pow((c + 0.055) / 1.055, vec3(2.4));
	return mix(low, high, step(vec3(0.04045), c));
}

vec4 sh_fetch(ivec2 base, int k) {
	return texelFetch(sh_tex, ivec2(base.x + k, base.y), 0);
}

vec3 evaluate_sh(int id, vec3 dir) {
	ivec2 base = ivec2((id % SH_PER_ROW) * sh_texels, id / SH_PER_ROW);
	vec4 t0 = sh_fetch(base, 0);
	vec3 result = SH_C0 * t0.rgb;
	if (sh_degree >= 1) {
		vec4 t1 = sh_fetch(base, 1);
		vec4 t2 = sh_fetch(base, 2);
		vec3 c1 = vec3(t0.a, t1.rg);
		vec3 c2 = vec3(t1.ba, t2.r);
		vec3 c3 = t2.gba;
		float x = dir.x;
		float y = dir.y;
		float z = dir.z;
		result += SH_C1 * (-y * c1 + z * c2 - x * c3);
		if (sh_degree >= 2) {
			vec4 t3 = sh_fetch(base, 3);
			vec4 t4 = sh_fetch(base, 4);
			vec4 t5 = sh_fetch(base, 5);
			vec4 t6 = sh_fetch(base, 6);
			vec3 c4 = t3.rgb;
			vec3 c5 = vec3(t3.a, t4.rg);
			vec3 c6 = vec3(t4.ba, t5.r);
			vec3 c7 = t5.gba;
			vec3 c8 = t6.rgb;
			float xx = x * x;
			float yy = y * y;
			float zz = z * z;
			float xy = x * y;
			float yz = y * z;
			float xz = x * z;
			result += SH_C2_0 * xy * c4
				+ SH_C2_1 * yz * c5
				+ SH_C2_2 * (2.0 * zz - xx - yy) * c6
				+ SH_C2_3 * xz * c7
				+ SH_C2_4 * (xx - yy) * c8;
			if (sh_degree >= 3) {
				vec4 t7 = sh_fetch(base, 7);
				vec4 t8 = sh_fetch(base, 8);
				vec4 t9 = sh_fetch(base, 9);
				vec4 t10 = sh_fetch(base, 10);
				vec4 t11 = sh_fetch(base, 11);
				vec3 c9 = vec3(t6.a, t7.rg);
				vec3 c10 = vec3(t7.ba, t8.r);
				vec3 c11 = t8.gba;
				vec3 c12 = t9.rgb;
				vec3 c13 = vec3(t9.a, t10.rg);
				vec3 c14 = vec3(t10.ba, t11.r);
				vec3 c15 = t11.gba;
				result += SH_C3_0 * y * (3.0 * xx - yy) * c9
					+ SH_C3_1 * xy * z * c10
					+ SH_C3_2 * y * (4.0 * zz - xx - yy) * c11
					+ SH_C3_3 * z * (2.0 * zz - 3.0 * xx - 3.0 * yy) * c12
					+ SH_C3_4 * x * (4.0 * zz - xx - yy) * c13
					+ SH_C3_5 * z * (xx - yy) * c14
					+ SH_C3_6 * x * (xx - 3.0 * yy) * c15;
			}
		}
	}
	return srgb_to_linear(result + vec3(0.5));
}

void vertex() {
	vec3 hidden = vec3(0.0, 0.0, 10.0);
	bool active = INSTANCE_ID < splat_count;
	int id = 0;
	vec4 pos_op = vec4(0.0);
	vec3 view_center = hidden;
	bool orthogonal = PROJECTION_MATRIX[3][3] > 0.5;
	if (active) {
		vec4 raw_id = texelFetch(order_tex, ivec2(INSTANCE_ID & (POS_WIDTH - 1), INSTANCE_ID >> 10), 0);
		ivec4 b = ivec4(round(raw_id * 255.0));
		id = b.r | (b.g << 8) | (b.b << 16) | (b.a << 24);
		ivec2 pos_uv = ivec2(id & (POS_WIDTH - 1), id >> 10);
		pos_op = texelFetch(pos_tex, pos_uv, 0);
		view_center = (MODELVIEW_MATRIX * vec4(pos_op.xyz, 1.0)).xyz;
		active = (orthogonal || view_center.z < -0.01) && pos_op.a > 0.0;
	}
	if (!active) {
		VERTEX = hidden;
		local_sigma = vec2(0.0);
		splat_colour = vec3(0.0);
		splat_opacity = 0.0;
	} else {
		ivec2 sr_uv = ivec2((id & (POS_WIDTH - 1)) * 2, id >> 10);
		vec4 sr0 = texelFetch(scale_rot_tex, sr_uv, 0);
		vec4 sr1 = texelFetch(scale_rot_tex, ivec2(sr_uv.x + 1, sr_uv.y), 0);
		vec3 scale = sr0.xyz;
		mat3 rot = quat_to_mat3(vec4(sr0.w, sr1.xyz));

		mat3 mv3 = mat3(MODELVIEW_MATRIX);
		vec3 a0 = mv3 * (rot[0] * scale.x);
		vec3 a1 = mv3 * (rot[1] * scale.y);
		vec3 a2 = mv3 * (rot[2] * scale.z);

		// Pixel focal lengths in the (+camera-right, +camera-up) screen frame; mapping back to view-space metres at
		// constant view_center.z lets Godot apply its own projection, Vulkan Y-flip and Reverse-Z depth unchanged.
		float fx = max(abs(PROJECTION_MATRIX[0][0]) * 0.5 * VIEWPORT_SIZE.x, 1e-4);
		float fy = max(abs(PROJECTION_MATRIX[1][1]) * 0.5 * VIEWPORT_SIZE.y, 1e-4);
		vec3 j0;
		vec3 j1;
		float cw;
		if (orthogonal) {
			cw = 1.0;
			j0 = vec3(fx, 0.0, 0.0);
			j1 = vec3(0.0, fy, 0.0);
		} else {
			float z = -view_center.z;
			cw = z;
			float lim_x = 1.3 / max(abs(PROJECTION_MATRIX[0][0]), 1e-4);
			float lim_y = 1.3 / max(abs(PROJECTION_MATRIX[1][1]), 1e-4);
			float tx = clamp(view_center.x / z, -lim_x, lim_x) * z;
			float ty = clamp(view_center.y / z, -lim_y, lim_y) * z;
			float inv_z = 1.0 / z;
			float inv_z2 = inv_z * inv_z;
			// Because view depth is z = -t_z, d(t_x / (-t_z))/dt_z = +t_x / z^2.
			j0 = vec3(fx * inv_z, 0.0, fx * tx * inv_z2);
			j1 = vec3(0.0, fy * inv_z, fy * ty * inv_z2);
		}
		vec3 p0 = vec3(dot(j0, a0), dot(j0, a1), dot(j0, a2));
		vec3 p1 = vec3(dot(j1, a0), dot(j1, a1), dot(j1, a2));
		float cov_a = dot(p0, p0) + low_pass_variance;
		float cov_b = dot(p0, p1);
		float cov_c = dot(p1, p1) + low_pass_variance;

		float mid = 0.5 * (cov_a + cov_c);
		float half_diff = 0.5 * (cov_a - cov_c);
		float rad = sqrt(half_diff * half_diff + cov_b * cov_b);
		float lambda1 = max(mid + rad, 1e-6);
		float lambda2 = max(mid - rad, 1e-6);
		vec2 v1;
		if (rad < 1e-8) {
			v1 = vec2(1.0, 0.0);
		} else if (half_diff >= 0.0) {
			v1 = normalize(vec2(half_diff + rad, cov_b));
		} else {
			v1 = normalize(vec2(cov_b, rad - half_diff));
		}
		vec2 v2 = vec2(-v1.y, v1.x);

		vec2 corner = VERTEX.xy;
		vec2 delta_px = (SIGMA_CUTOFF * sqrt(lambda1) * corner.x) * v1
			+ (SIGMA_CUTOFF * sqrt(lambda2) * corner.y) * v2;
		VERTEX = view_center + vec3(delta_px.x * cw / fx, delta_px.y * cw / fy, 0.0);
		local_sigma = SIGMA_CUTOFF * corner;
		splat_opacity = pos_op.a;

		vec3 view_dir;
		if (orthogonal) {
			view_dir = normalize((inverse(MODEL_MATRIX) * vec4(-INV_VIEW_MATRIX[2].xyz, 0.0)).xyz);
		} else {
			vec3 cam_local = (inverse(MODEL_MATRIX) * vec4(CAMERA_POSITION_WORLD, 1.0)).xyz;
			vec3 offset = pos_op.xyz - cam_local;
			float dist_sq = dot(offset, offset);
			view_dir = dist_sq > 1e-12 ? offset * inversesqrt(dist_sq) : vec3(0.0, 0.0, -1.0);
		}
		splat_colour = evaluate_sh(id, view_dir);
	}
}

void fragment() {
	float r2 = dot(local_sigma, local_sigma);
	if (r2 > SIGMA_CUTOFF_SQ) {
		discard;
	}
	float alpha = splat_opacity * exp(-0.5 * r2);
	if (alpha < 1e-4) {
		discard;
	}
	ALBEDO = splat_colour;
	ALPHA = alpha;
}
