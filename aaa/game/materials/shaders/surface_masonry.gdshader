// Plaster, concrete and stone: mottled base, an optional paint coat that peels from the bottom and where
// damp, vertical run-off streaks, a waterline tide mark, and puddles on horizontal faces.
shader_type spatial;

#include "surface_common.gdshaderinc"

uniform vec3 base_color : source_color = vec3(0.48, 0.47, 0.45);
uniform vec3 paint_color : source_color = vec3(0.74, 0.72, 0.62);
uniform float paint_amount : hint_range(0.0, 1.0) = 0.0;
uniform float peel : hint_range(0.0, 1.0) = 0.4;
uniform float streaks : hint_range(0.0, 1.0) = 0.5;
uniform float base_roughness : hint_range(0.1, 1.0) = 0.9;
uniform float grain : hint_range(0.0, 1.0) = 0.5;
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
	float broad = fbm3(world_pos * 0.9, 4);
	float fine = fbm3(world_pos * 22.0, 3);
	float pits = smoothstep(0.62, 0.7, value_noise3(world_pos * 60.0));

	vec3 bare = base_color * (0.75 + 0.5 * broad) * (0.9 + 0.2 * fine);
	bare *= 1.0 - 0.35 * pits * grain;

	// Paint peels where the wall was damp: from the floor up, and round the edges of noise patches.
	float low = smoothstep(2.6, 0.2, world_pos.y);
	float peel_field = fbm3(world_pos * vec3(1.6, 1.1, 1.6) + 5.0, 5) + 0.35 * low * peel;
	float painted = paint_amount * (1.0 - smoothstep(0.62 - 0.3 * peel, 0.66 - 0.3 * peel, peel_field));
	vec3 paint = paint_color * (0.9 + 0.2 * broad);
	vec3 albedo = mix(bare, paint, painted);
	float rough = mix(base_roughness, 0.6, painted);

	// Run-off: narrow vertical streaks on walls, stronger lower down.
	vec2 side = box_project(world_pos, wn);
	float wall = 1.0 - abs(wn.y);
	float run = smoothstep(0.55, 0.8, fbm2(vec2(side.x * 9.0, side.y * 0.35), 4)) * wall;
	albedo *= 1.0 - streaks * 0.45 * run * (0.4 + 0.6 * low);

	float below = smoothstep(waterline + 0.02, waterline - 0.03, world_pos.y);
	albedo = mix(albedo, albedo * vec3(0.6, 0.62, 0.5), below * 0.6);

	vec2 wet = puddles(world_pos, wn, wetness);
	apply_wetness(wet, 0.9, albedo, rough);

	float edge = smoothstep(0.0, 0.02, abs(painted - 0.5) - 0.48);
	float height = (fine - 0.5) * 0.0012 * grain - pits * 0.0015 * grain + painted * 0.0006 * edge;
	NORMAL = bump_normal(VERTEX, NORMAL, height * (1.0 - wet.x));

	ALBEDO = albedo;
	ROUGHNESS = clamp(rough, 0.02, 1.0);
	METALLIC = 0.0;
}
