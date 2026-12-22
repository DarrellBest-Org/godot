// A whole displaced material around pom.gdshaderinc: uniforms, vertex() and light() (the default lighting plus the
// relief's own soft shadow from the sun). Define POM_HEIGHT first, include this, then write fragment():
//
//     void fragment() {
//         PomFrame frame = pom_box_frame(pom_world_position, normalize(pom_world_normal),
//                 normalize(mat3(INV_VIEW_MATRIX) * VIEW));
//         if (IN_SHADOW_PASS) {
//             DEPTH = pom_depth_value((VIEW_MATRIX * vec4(pom_floor(frame), 1.0)).xyz, PROJECTION_MATRIX);
//         } else {
//             PomHit hit = pom_surface(frame, length(VERTEX));
//             vec3 at = (VIEW_MATRIX * vec4(hit.position, 1.0)).xyz;
//             DEPTH = pom_depth_value(at, PROJECTION_MATRIX);
//             LIGHT_VERTEX = at;
//             ... look up everything at hit.uv with textureGrad(map, hit.uv, frame.uv_dx, frame.uv_dy) ...
//         }
//     }
//
// The shadow map gets the relief's floor, not the mesh's face: the hits lie below that face and it would shade them all.

#include "res://addons/aaa_render/shaders/pom.gdshaderinc"

group_uniforms relief;
uniform float pom_depth_m : hint_range(0.0, 0.2, 0.001) = 0.03;
// The cost knob. 0 turns the relief off and leaves plain normal mapping.
uniform int pom_max_steps : hint_range(0, 128) = 32;
uniform int pom_min_steps : hint_range(1, 32) = 6;
uniform float pom_feature_m : hint_range(0.0005, 0.05, 0.0005) = 0.004;
uniform float pom_fade_start_m = 12.0;
uniform float pom_fade_end_m = 20.0;
// Sines: flat at 1 degree above the surface, full from 4. The march itself holds up at 7 degrees (measured).
uniform float pom_graze_flat : hint_range(0.0, 1.0) = 0.02;
uniform float pom_graze_full : hint_range(0.0, 1.0) = 0.07;
uniform int pom_shadow_steps : hint_range(0, 64) = 24;
uniform float pom_sun_softness : hint_range(0.001, 0.3) = 0.02;
// Lamps march too: one march for each lamp in reach of the pixel.
uniform bool pom_lamp_shadows = false;
group_uniforms;

varying vec3 pom_world_position;
varying vec3 pom_world_normal;
// From fragment() to light().
varying vec4 pom_lit_hit;  // uv, height, faded depth
varying float pom_lit_footprint;

void vertex() {
	pom_world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	pom_world_normal = normalize(MODEL_NORMAL_MATRIX * NORMAL);
}

PomHit pom_surface(PomFrame frame, float eye_distance) {
	PomSettings settings;
	settings.depth_m = pom_depth_m;
	settings.min_steps = pom_min_steps;
	settings.max_steps = pom_max_steps;
	settings.feature_m = pom_feature_m;
	settings.fade_start_m = pom_fade_start_m;
	settings.fade_end_m = pom_fade_end_m;
	settings.graze_flat = pom_graze_flat;
	settings.graze_full = pom_graze_full;
	PomHit hit = pom_march(frame, settings, eye_distance);
	return hit;
}

// World position on the relief's floor along the view ray (the light's, in a shadow pass). At least 2 mm down: writing
// DEPTH loses the shadow map's slope bias, and a flat surface would speckle itself.
vec3 pom_floor(PomFrame frame) {
	float depth_m = pom_max_steps > 0 ? max(pom_depth_m, 0.002) : 0.002;
	return frame.position - frame.to_eye * depth_m / max(dot(frame.normal, frame.to_eye), 0.1);
}

void light() {
	// Never true. Godot 4.7 draws shaders that only write DEPTH with a shared material in the depth prepass and in
	// shadow maps, which ignores that DEPTH: the flat mesh then hides the relief behind it. A discard anywhere in the
	// shader makes it use this one (uses_shared_shadow_material() in scene_shader_forward_clustered.h).
	if (pom_lit_hit.w < -1.0) {
		discard;
	}
	float seen = 1.0;
	if (LIGHT_IS_DIRECTIONAL || pom_lamp_shadows) {
		PomFrame frame;
		frame.normal = normalize(pom_world_normal);
		pom_box_axes(frame.normal, frame.u_axis, frame.v_axis);
		PomHit hit;
		hit.uv = pom_lit_hit.xy;
		hit.height = pom_lit_hit.z;
		hit.depth_m = pom_lit_hit.w;
		hit.footprint = pom_lit_footprint;
		vec3 to_light = normalize(mat3(INV_VIEW_MATRIX) * LIGHT);
		seen = pom_shadow(frame, hit, to_light, pom_feature_m, pom_shadow_steps, pom_sun_softness);
	}
	pom_default_light(NORMAL, LIGHT, VIEW, LIGHT_COLOR * ATTENUATION * seen, ALBEDO, ROUGHNESS, METALLIC,
			SPECULAR_AMOUNT, DIFFUSE_LIGHT, SPECULAR_LIGHT);
}
