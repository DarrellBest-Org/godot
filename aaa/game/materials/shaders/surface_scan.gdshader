// A photographed surface (plaster, concrete, brick) from a PBR scan: albedo, normal and AO/roughness/metal
// laid in world space at the scan's real size, with a tint, run-off streaks, a waterline stain and puddles
// on floors. Scans come from aaa_assets.json (`aaa assets fetch`).
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/wear.gdshaderinc"

uniform sampler2D albedo_map : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D normal_map : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D arm_map : filter_linear_mipmap_anisotropic, repeat_enable;  // r AO, g roughness, b metal
uniform float scan_size_m = 3.0;
uniform vec3 tint : source_color = vec3(1.0);
uniform float brightness : hint_range(0.2, 2.0) = 1.0;
// How much of the scan's own contrast shows, as a minimum and in patches: a 3 m photo with strong blotches
// repeats visibly across a wall, so outside the patches it fades toward its average colour.
uniform float detail_min : hint_range(0.0, 1.0) = 0.35;
uniform float detail_patch_m = 5.0;
uniform float normal_strength : hint_range(0.0, 3.0) = 1.0;
uniform float ao_strength : hint_range(0.0, 1.0) = 1.0;
uniform float streaks : hint_range(0.0, 1.0) = 0.4;
uniform vec3 stain_color : source_color = vec3(0.32, 0.27, 0.2);
uniform float stain : hint_range(0.0, 1.0) = 0.4;
uniform float wetness : hint_range(0.0, 1.0) = 0.0;
uniform float waterline = -100.0;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	vec3 wn = normalize(world_normal);
	ScanFrame frame = scan_frame(world_pos, wn, scan_size_m);
	vec3 photo = scan_texture(albedo_map, frame.uv).rgb;
	vec3 average = textureLod(albedo_map, vec2(0.5), 12.0).rgb;
	float detail = mix(detail_min, 1.0, smoothstep(0.4, 0.7, fbm3(world_pos / detail_patch_m + 9.0, 3)));
	vec3 albedo = mix(average, photo, detail) * tint * brightness;
	vec3 arm = scan_texture(arm_map, frame.uv).rgb;
	float rough = arm.g;

	// Damp stains rising from the floor and pooling in broad patches.
	float wall = 1.0 - abs(wn.y);
	float low = smoothstep(2.2, 0.0, world_pos.y);
	float patch = smoothstep(0.5, 0.75, fbm3(world_pos * 0.35 + 2.0, 4) + 0.25 * low);
	albedo = mix(albedo, albedo * stain_color * 2.2, stain * patch * 0.8);

	// Run-off from above: narrow dark streaks on walls. Inside a wear volume the baked run-off decides where
	// they go (wear_apply below), so the noise-placed streaks fade out there.
	Wear wear = wear_at(world_pos, wn);
	vec2 side = box_project(world_pos, wn);
	float run = smoothstep(0.58, 0.82, fbm2(vec2(side.x * 7.0, side.y * 0.3), 4)) * wall * (1.0 - 0.8 * wear.present);
	albedo *= 1.0 - streaks * 0.5 * run;
	rough = mix(rough, 0.95, streaks * run * 0.5);

	float below = smoothstep(waterline + 0.02, waterline - 0.03, world_pos.y);
	albedo = mix(albedo, albedo * vec3(0.55, 0.6, 0.45), below * 0.6);

	wear_apply(wear, world_pos, wn, 0.9, albedo, rough);
	// Paint and plaster wear back on outside edges: a lighter, rougher, slightly broken rim.
	float worn = wear.edge * smoothstep(0.45, 0.7, fbm3(world_pos * 18.0, 3));
	albedo = mix(albedo, albedo * 1.25 + 0.04, worn * 0.6);
	rough = mix(rough, 0.95, worn);

	vec2 wet = puddles(world_pos, wn, clamp(wetness + 0.7 * wear.sky, 0.0, 1.0));
	apply_wetness(wet, 0.85, albedo, rough);

	vec3 n = scan_world_normal(normal_map, frame, wn, normal_strength * (1.0 - wet.x));
	NORMAL = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
	ALBEDO = albedo;
	ROUGHNESS = clamp(rough, 0.02, 1.0);
	METALLIC = arm.b;
	AO = mix(1.0, arm.r, ao_strength);
	AO_LIGHT_AFFECT = 0.3;
}
