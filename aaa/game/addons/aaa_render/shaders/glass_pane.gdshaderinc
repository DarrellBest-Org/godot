// The pane shader itself, shared by glass_surface.gdshader and glass_surface_plain.gdshader, so that swapping one for
// the other keeps every material parameter.

#include "glass_surface.gdshaderinc"
#include "glass_grime.gdshaderinc"

group_uniforms pane;
/// Metres of glass, times thickness_map's red. The mesh does not set it: a flat quad can be a 6 mm pane.
uniform float thickness : hint_range(0.0, 1.0, 0.0001) = 0.004;
uniform sampler2D thickness_map : hint_default_white, repeat_enable, filter_linear_mipmap;
/// 0 polished, 0.4 frosted. Blurs what is behind the more the farther it is, and the reflection.
uniform float roughness : hint_range(0.0, 1.0) = 0.0;
uniform sampler2D roughness_map : hint_default_white, repeat_enable, filter_linear_mipmap;
/// Old drawn glass: the slope of its front face against its back (0.01 is plainly wavy).
uniform float waviness : hint_range(0.0, 0.1, 0.0001) = 0.0;
uniform float wave_size : hint_range(0.01, 2.0) = 0.12;
uniform sampler2D normal_map : hint_normal, repeat_enable, filter_linear_mipmap;
/// Relief on the front face (needs a mesh with tangents). 0 is off.
uniform float normal_strength : hint_range(0.0, 2.0) = 0.0;
/// On for a pane modelled as a closed box or bottle: only its near side draws, `thickness` standing for the rest.
/// Off for a single quad seen from both sides.
uniform bool closed_mesh = true;
group_uniforms;

varying vec3 local_metres;
varying vec3 local_normal;

void vertex() {
	// The pane's own axes in real metres, so dirt moves with an opening window.
	vec3 scale = vec3(length(MODEL_MATRIX[0].xyz), length(MODEL_MATRIX[1].xyz), length(MODEL_MATRIX[2].xyz));
	local_metres = VERTEX * scale;
	local_normal = NORMAL;
}

void fragment() {
	if (closed_mesh && !FRONT_FACING) {
		discard;
	}
	vec3 facing = abs(local_normal);
	mat3 to_view = mat3(normalize(MODEL_NORMAL_MATRIX[0]), normalize(MODEL_NORMAL_MATRIX[1]), normalize(MODEL_NORMAL_MATRIX[2]));
	vec2 on_pane = local_metres.xy;
	vec3 across = to_view[0];
	vec3 up = to_view[1];
	if (facing.y > facing.x && facing.y > facing.z) {
		on_pane = local_metres.xz;
		up = to_view[2];
	} else if (facing.x > facing.z) {
		on_pane = local_metres.zy;
		across = to_view[2];
	}
	across = mat3(VIEW_MATRIX) * across;
	up = mat3(VIEW_MATRIX) * up;

	GlassGrime grime = glass_grime(on_pane);
	vec3 back = normalize(NORMAL);
	if (cracks > 0.0) {
		back = normalize(back + across * grime.tilt.x + up * grime.tilt.y);
	}
	vec3 front = back;
	if (waviness > 0.0) {
		vec2 w = on_pane / wave_size;
		vec2 slope = vec2(grime_fbm(w * vec2(1.0, 0.35), 2), grime_fbm(w * vec2(0.6, 0.35) + 40.0, 2)) - 0.5;
		front = normalize(front + 4.0 * waviness * (across * slope.x + up * slope.y));
	}
	if (normal_strength > 0.0) {
		vec2 relief = (texture(normal_map, UV).xy * 2.0 - 1.0) * normal_strength;
		front = normalize(front + TANGENT * relief.x + BINORMAL * relief.y);
	}

	float metres_thick = thickness * texture(thickness_map, UV).r;
	float rough = clamp(roughness * texture(roughness_map, UV).r, 0.0, 1.0);
	vec3 look = glass_look(VERTEX, PROJECTION_MATRIX);
	float cos_i = clamp(dot(-look, front), 0.0, 1.0);
	float fresnel = glass_fresnel(cos_i, ior);
	vec3 inner = glass_absorb(glass_trace(VERTEX, look, front, back, ior, metres_thick).path);
	vec2 red = glass_slab(fresnel, inner.r);
	vec2 green = glass_slab(fresnel, inner.g);
	vec2 blue = glass_slab(fresnel, inner.b);
	vec3 through = vec3(red.y, green.y, blue.y);
	float reflected = glass_luminance(vec3(red.x, green.x, blue.x));

	// Dirt and fracture faces are matt and in front of the glass: they take from everything the glass does.
	float cover = 1.0 - (1.0 - grime.cover) * (1.0 - 0.85 * grime.crack);
	through *= 1.0 - cover;
	vec3 matt = mix(dust_color, vec3(0.85), grime.crack / max(grime.crack + grime.cover, 1e-4));

	float keep = glass_keep(through);
	vec3 tint = vec3(0.0);
#ifdef GLASS_NO_SCREEN
	// One opacity cannot colour what is behind, so deep colours show as a little diffuse colour instead.
	float strongest = max(max(inner.r, max(inner.g, inner.b)), 1e-4);
	float chroma = 1.0 - min(inner.r, min(inner.g, inner.b)) / strongest;
	keep = glass_luminance(through);
	tint = 0.5 * chroma * (1.0 - glass_luminance(inner)) * (1.0 - cover) * inner / strongest;
#else
	float metres;
	vec3 behind = glass_behind(VERTEX, look, front, back, metres_thick, rough, SCREEN_UV, VIEWPORT_SIZE,
			PROJECTION_MATRIX, INV_PROJECTION_MATRIX, metres);
	vec3 here = texelFetch(glass_screen, ivec2(FRAGCOORD.xy), 0).rgb;
	// EXPOSURE undoes the scaling Godot gives emission: the copy is already exposed.
	EMISSION = (through * behind - keep * here) * EXPOSURE;
#endif
	ALPHA = 1.0 - keep;
	PREMUL_ALPHA_FACTOR = 1.0;

	NORMAL = front;
	ALBEDO = matt * cover + tint;
	BACKLIGHT = matt * cover * 0.6;
	METALLIC = 0.0;
	ROUGHNESS = mix(rough, 0.9, cover);
	SPECULAR = glass_specular(reflected, cos_i) * (1.0 - cover);
}
