// Steel: bare or painted, with rust that blooms in patches and creeps up from the floor.
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/wear.gdshaderinc"

uniform vec3 metal_color : source_color = vec3(0.56, 0.57, 0.58);
uniform vec3 paint_color : source_color = vec3(0.20, 0.27, 0.25);
uniform float paint_amount : hint_range(0.0, 1.0) = 0.0;
uniform float rust_amount : hint_range(0.0, 1.0) = 0.4;
uniform float polish_roughness : hint_range(0.02, 1.0) = 0.3;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	float broad = fbm3(world_pos * 5.0, 4);
	float fine = fbm3(world_pos * 60.0, 3);
	float low = smoothstep(1.2, 0.0, world_pos.y) * 0.25;
	// Rust blooms where water runs or stands (baked run-off and sky) and in joints and crevices.
	Wear wear = wear_at(world_pos, world_normal);
	low += 0.35 * wear.runoff + 0.25 * wear.crevice + 0.15 * wear.sky;
	float rust = smoothstep(0.62 - 0.4 * rust_amount, 0.7 - 0.4 * rust_amount, broad + low) * step(0.001, rust_amount);
	float chipped = smoothstep(0.5, 0.56, fbm3(world_pos * 9.0 + 3.0, 4) + 0.3 * rust);
	float painted = paint_amount * (1.0 - chipped);

	vec3 rust_color = mix(vec3(0.24, 0.10, 0.04), vec3(0.45, 0.22, 0.08), fine);
	vec3 albedo = mix(metal_color, paint_color * (0.85 + 0.3 * fine), painted);
	albedo = mix(albedo, rust_color, rust);

	ALBEDO = albedo;
	METALLIC = (1.0 - painted) * (1.0 - rust);
	ROUGHNESS = mix(mix(polish_roughness * (0.8 + 0.5 * fine), 0.55, painted), 0.92, rust);
	NORMAL = bump_normal(VERTEX, NORMAL, (fine - 0.5) * 0.0008 * rust + painted * 0.0003);
}
