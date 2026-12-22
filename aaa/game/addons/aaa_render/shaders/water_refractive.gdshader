// Still or gently moving water in a basin, as one refracting interface: the floor is lifted and bent by Snell's law
// and coloured by the length of water the ray crosses (from the depth texture), so the deep end is darker and
// greener by itself. Put it on a plane at the water's level; it is seen from above only.
shader_type spatial;
render_mode blend_premul_alpha, depth_draw_never, cull_back, fog_disabled;

#define GLASS_SINGLE_INTERFACE
#include "glass_surface.gdshaderinc"
#include "glass_grime.gdshaderinc"

group_uniforms water;
/// Light the water itself scatters back: its murk. Reached after a few murk_distance metres.
uniform vec3 scatter_color : source_color = vec3(0.10, 0.20, 0.17);
uniform float murk_distance : hint_range(0.05, 100.0, 0.01) = 12.0;
/// The steepest slope of the ripples, about.
uniform float ripple : hint_range(0.0, 0.3, 0.001) = 0.03;
uniform float ripple_size : hint_range(0.05, 5.0) = 0.45;
uniform float ripple_speed : hint_range(0.0, 1.0) = 0.12;
group_uniforms;

varying vec3 world_pos;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

float water_height(vec2 p) {
	float t = TIME * ripple_speed;
	return grime_noise(p + vec2(t, 0.6 * t)) + 0.45 * grime_noise(p * 2.3 + vec2(-1.3 * t, 0.9 * t) + 7.0);
}

void fragment() {
	vec3 normal = normalize(NORMAL);
	if (ripple > 0.0) {
		vec2 p = world_pos.xz / ripple_size;
		const float STEP = 0.08;
		float h = water_height(p);
		vec2 slope = vec2(water_height(p + vec2(STEP, 0.0)) - h, water_height(p + vec2(0.0, STEP)) - h) / STEP;
		normal = normalize(normal - ripple * (mat3(VIEW_MATRIX) * vec3(slope.x, 0.0, slope.y)));
	}
	vec3 look = glass_look(VERTEX, PROJECTION_MATRIX);
	float cos_i = clamp(dot(-look, normal), 0.0, 1.0);
	float fresnel = glass_fresnel(cos_i, ior);
	float metres;
	vec3 behind = glass_behind(VERTEX, look, normal, normal, 0.0, 0.0, SCREEN_UV, VIEWPORT_SIZE, PROJECTION_MATRIX,
			INV_PROJECTION_MATRIX, metres);
	float clear = exp(-metres / murk_distance);
	vec3 through = (1.0 - fresnel) * glass_absorb(metres) * clear;
	float keep = glass_keep(through);
	vec3 here = texelFetch(glass_screen, ivec2(FRAGCOORD.xy), 0).rgb;
	EMISSION = (through * behind - keep * here) * EXPOSURE;
	ALPHA = 1.0 - keep;
	PREMUL_ALPHA_FACTOR = 1.0;
	NORMAL = normal;
	ALBEDO = scatter_color * (1.0 - clear) * (1.0 - fresnel);
	METALLIC = 0.0;
	ROUGHNESS = 0.02;
	SPECULAR = glass_specular(fresnel, cos_i);
}
