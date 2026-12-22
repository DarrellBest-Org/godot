// Weathered planks: grain runs along UV.x (meters), bleached and cracked by years of damp.
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/wear.gdshaderinc"

uniform vec3 wood_color : source_color = vec3(0.36, 0.23, 0.13);
uniform float weathering : hint_range(0.0, 1.0) = 0.6;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	float plank = hash21(floor(UV.yy * 10.0 + 0.5));
	float grain = fbm2(vec2(UV.x * 3.0 + plank * 20.0, UV.y * 70.0), 4);
	float rings = 0.5 + 0.5 * sin((grain * 9.0 + UV.y * 40.0) * 3.0);
	float gray = weathering * smoothstep(0.3, 0.8, fbm3(world_pos * 2.0, 3) + 0.2);

	vec3 albedo = wood_color * (0.7 + 0.5 * grain) * (0.85 + 0.15 * rings);
	albedo = mix(albedo, vec3(dot(albedo, vec3(0.33))) * 1.5 + 0.08, gray);

	float rough = mix(0.55, 0.9, gray);
	wear_apply(wear_at(world_pos, world_normal), world_pos, world_normal, 0.8, albedo, rough);
	ALBEDO = albedo;
	ROUGHNESS = rough;
	NORMAL = bump_normal(VERTEX, NORMAL, (rings - 0.5) * 0.0004 + (grain - 0.5) * 0.0008);
}
