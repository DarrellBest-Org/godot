// Steel in debris, from metal_debris.gd: rusted reinforcing bar, sections with flaking paint, zinc-coated sheet rusting
// through. Vertex colour: r = the piece's random, g = its part (0 bar, 0.25 section, 0.5 sheet), b = which paint.
// UV = meters along and across the piece; UV2.x = height above the ground (m). No textures needed.
shader_type spatial;
render_mode cull_disabled;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform vec3 rust_dark : source_color = vec3(0.22, 0.12, 0.08);
uniform vec3 rust_bright : source_color = vec3(0.52, 0.27, 0.13);
uniform vec3 zinc : source_color = vec3(0.46, 0.47, 0.47);
uniform vec3 paint_a : source_color = vec3(0.2, 0.28, 0.25);
uniform vec3 paint_b : source_color = vec3(0.36, 0.32, 0.25);
// 0 as fitted, 1 rusted through and through. Bars are always all rust.
uniform float rust : hint_range(0.0, 1.0) = 0.75;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	bool bar = COLOR.g < 0.1;
	bool sheet = COLOR.g > 0.4;
	vec3 p = world_pos + COLOR.r * 17.0;
	float broad = fbm(p * 6.0);
	float fine = fbm(p * 45.0);
	float speckle = fbm(p * 160.0);
	float detail = smoothstep(0.004, 0.0015, length(fwidth(world_pos)));

	vec3 rusty = mix(rust_dark, rust_bright, smoothstep(0.3, 0.62, 0.6 * fine + 0.4 * broad)) * (0.6 + 0.8 * speckle);
	// Rust starts at edges and in low spots and spreads in blooms; runs follow the steel's length.
	float runs = fbm(vec3(UV.x * 3.0, UV.y * 40.0, COLOR.r * 9.0));
	float bloom = bar ? 1.0 : smoothstep(0.03, -0.03, 0.75 * broad + 0.25 * runs - mix(0.2, 0.62, rust) - 0.12 * (COLOR.r - 0.5));
	vec3 coat = sheet ? zinc * (0.65 + 0.5 * n3(p * 22.0)) : (COLOR.b < 0.4 ? paint_a : paint_b) * (0.4 + 0.5 * broad + 0.45 * runs);  // grime runs
	float flaked = sheet ? 0.0 : smoothstep(0.0, 0.06, bloom) * (1.0 - bloom);
	vec3 albedo = mix(coat, rusty, bloom) * (1.0 - 0.5 * flaked);
	float metal = sheet ? 0.75 * (1.0 - bloom) : 0.0;
	float rough = mix(sheet ? 0.42 + 0.25 * fine : 0.5 + 0.2 * fine, 0.92, bloom);

	float height = bloom * (speckle - 0.5) * 0.0012 - flaked * 0.0004;
	if (bar) {  // slanted ribs, 8 mm apart, with a plain seam on each side
		float rib = smoothstep(0.55, 0.85, sin((UV.x + 0.45 * UV.y) * 785.0) * 0.5 + 0.5);
		height += rib * 0.0012 * detail;
		albedo *= mix(1.0, 0.7 + 0.5 * rib, detail);
	}
	vec3 wn = normalize(world_normal) * (FRONT_FACING ? 1.0 : -1.0);
	float water;
	float occlusion = weather(albedo, rough, wn, world_pos, broad, fine, COLOR.r, 0.0, UV2.x, bar ? 0.6 : (sheet ? 0.4 : 0.7), water);
	NORMAL = bump(VERTEX, NORMAL, height * (1.0 - 0.6 * water));
	ALBEDO = albedo;
	METALLIC = metal * (1.0 - 0.5 * water);
	ROUGHNESS = rough;
	SPECULAR = mix(0.4, 0.5, water);
	AO = occlusion;
	AO_LIGHT_AFFECT = 0.6;
}
