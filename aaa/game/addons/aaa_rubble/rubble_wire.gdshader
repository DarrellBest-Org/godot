// Cable, tie wire and flexible conduit, from loose_wire.gd. Vertex colour: r = the strand's random, g = its part (0 jacket,
// 0.125 insulated core, 0.25 copper, 0.375 tie wire, 0.5 conduit, 0.625 its inside, 0.75 a cut face), b = which jacket (0
// black, 0.4 grey, 0.8 white) or core, a = how tight it bends (on a cut face: 1 with three cores). UV = meters along and
// turns around; on a cut face the place on it, -1 to 1. UV2 = height above the ground, radius (m). No textures needed.
shader_type spatial;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform vec3 jacket_black : source_color = vec3(0.12, 0.118, 0.115);
uniform vec3 jacket_grey : source_color = vec3(0.42, 0.42, 0.41);
uniform vec3 jacket_white : source_color = vec3(0.72, 0.69, 0.61);
uniform vec3 core_a : source_color = vec3(0.36, 0.2, 0.13);
uniform vec3 core_b : source_color = vec3(0.16, 0.28, 0.46);
uniform vec3 core_c : source_color = vec3(0.4, 0.5, 0.16);
uniform vec3 copper : source_color = vec3(0.68, 0.46, 0.34);
uniform vec3 rust_dark : source_color = vec3(0.17, 0.11, 0.085);
uniform vec3 rust_bright : source_color = vec3(0.4, 0.25, 0.165);
uniform vec3 zinc : source_color = vec3(0.5, 0.51, 0.51);
// How far the plastic has aged: bloom, yellowing, cracks where it bends.
uniform float perished : hint_range(0.0, 1.0) = 0.65;
// The thinnest a strand is drawn (pixels). Under one pixel it breaks into dots that crawl as the camera moves, so far
// strands are drawn wider than they are, and dissolve once they would be more than about five times too wide.
uniform float min_pixels : hint_range(0.0, 4.0) = 1.2;

varying vec3 world_pos;
varying vec3 world_normal;
varying flat float shown;
varying flat float pixels;

void vertex() {
	shown = 1.0;
	pixels = 100.0;
	bool tube = COLOR.g < 0.6;
	if (!IN_SHADOW_PASS && min_pixels > 0.0) {
		vec3 view = (MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
		float away = PROJECTION_MATRIX[3][3] == 1.0 ? 1.0 : max(-view.z, 0.01);
		float pixel = 2.0 * away / (abs(PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE.y);
		float least = 0.5 * min_pixels * pixel;
		shown = UV2.y / max(UV2.y, least);
		pixels = 2.0 * UV2.y / pixel;
		if (tube) {
			VERTEX += NORMAL * max(least - UV2.y, 0.0);
		}
	}
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	if (shown < 0.25) {
		float grain = fract(52.9829189 * fract(dot(floor(FRAGCOORD.xy), vec2(0.06711056, 0.00583715))));
		if (smoothstep(0.12, 0.25, shown) <= grain) {
			discard;
		}
	}
	// A strand two pixels wide shows a lit and a shaded side in turn, as dashes: it is shaded as a flat band instead.
	float round_it = smoothstep(1.5, 5.0, pixels);
	vec3 normal = normalize(mix(VIEW, NORMAL, mix(0.25, 1.0, round_it)));
	int part = int(round(COLOR.g * 8.0));
	float piece = COLOR.r;
	vec3 p = world_pos + piece * 17.0;
	float broad = fbm(p * 7.0);
	float footprint = length(fwidth(world_pos));
	// Grain finer than a pixel would break a thin strand into dashes: it fades to its mean.
	float fine = mix(0.47, fbm(p * 60.0), smoothstep(0.008, 0.002, footprint));
	float speckle = mix(0.47, fbm(p * 220.0), smoothstep(0.002, 0.0006, footprint));
	float near = smoothstep(0.0016, 0.0005, footprint);
	float height = 0.0;
	vec3 albedo;
	float rough;
	float metal = 0.0;
	float holds = 0.4;
	float shade = 1.0;
	vec3 jacket = COLOR.b < 0.2 ? jacket_black : (COLOR.b < 0.6 ? jacket_grey : jacket_white);

	if (part == 0 || part == 6) {
		// Old PVC: plasticizer gone, a chalky bloom on the dark ones, yellow and brown on the light ones, scuffs along it.
		float scuff = smoothstep(0.52, 0.66, fbm(vec3(UV.x * 14.0, UV.y * 9.0, piece * 31.0)));
		float age = perished * (0.55 + 0.9 * broad);
		if (COLOR.b < 0.2) {
			albedo = mix(jacket, vec3(0.06, 0.058, 0.054), age * (0.2 + 0.5 * fine)) * (0.75 + 0.5 * fine);
			albedo = mix(albedo, vec3(0.08, 0.077, 0.072), scuff * 0.5);
		} else {
			albedo = jacket * mix(vec3(1.0), COLOR.b < 0.6 ? vec3(0.86, 0.82, 0.74) : vec3(0.9, 0.78, 0.55), age);
			albedo *= (0.62 + 0.55 * broad) * (1.0 - 0.35 * scuff) * (0.85 + 0.3 * fine);
			// Handled and trodden on: brown grime in blotches.
			float grimy = smoothstep(0.42, 0.62, 0.6 * fbm(p * 19.0) + 0.4 * fine + 0.1 * (piece - 0.5));
			albedo = mix(albedo, albedo * vec3(0.42, 0.37, 0.31), grimy * 0.8);
		}
		rough = 0.62 + 0.2 * age + 0.08 * fine;
		// Cracks right round it where it is bent tightest.
		float ring = fbm(vec3(UV.x * 420.0, UV.y * 2.0, piece * 13.0));
		float crack = smoothstep(0.6, 0.66, ring) * smoothstep(0.35, 0.75, COLOR.a * (0.6 + 0.8 * broad)) * perished * near;
		albedo *= 1.0 - 0.6 * crack;
		height = -0.00025 * crack + (fine - 0.5) * 0.0002;
		if (part == 6) {
			float r = length(UV);
			albedo *= 0.8;
			if (COLOR.a > 0.5) {
				float inner = 1.0;
				float metal_dot = 1.0;
				for (int i = 0; i < 3; i++) {
					float turn = piece * 40.0 + float(i) * 2.0944;
					float d = length(UV - 0.44 * vec2(cos(turn), sin(turn)));
					if (d < 0.37) {
						albedo = (i == 0 ? core_a : (i == 1 ? core_b : core_c)) * 0.7;
					}
					metal_dot = min(metal_dot, d);
					inner = min(inner, abs(d - 0.38));
				}
				albedo = mix(albedo, copper * 0.55, step(metal_dot, 0.2));
				albedo *= mix(0.45, 1.0, smoothstep(0.0, 0.06, inner));
			} else {
				albedo = mix(albedo, copper * 0.55, step(r, 0.5));
			}
		}
	} else if (part == 1) {
		albedo = (COLOR.b < 0.2 ? core_a : (COLOR.b < 0.6 ? core_b : core_c)) * (0.55 + 0.6 * broad) * (0.85 + 0.3 * fine);
		rough = 0.6 + 0.15 * fine;
	} else if (part == 2) {
		// Tarnished brown, still bright where it was bent.
		float tarnish = smoothstep(0.3, 0.6, fine * 0.6 + broad * 0.5);
		albedo = mix(copper, copper * vec3(0.3, 0.29, 0.28), 0.35 + 0.65 * tarnish);
		rough = mix(0.38, 0.75, tarnish);
		metal = mix(0.95, 0.35, tarnish);
		holds = 0.35;
	} else if (part == 3) {
		albedo = mix(rust_dark, rust_bright, smoothstep(0.3, 0.62, 0.6 * fine + 0.4 * broad)) * (0.6 + 0.8 * speckle);
		rough = 0.92;
		height = (speckle - 0.5) * 0.0003;
		holds = 0.4;
	} else {
		// Interlocked zinc strip wound round and round: a round-backed ridge every 5 mm with a dark lap between them.
		float turn = fract(UV.x / 0.005 + UV.y);
		float ridge = sqrt(max(1.0 - pow(turn * 2.0 - 1.0, 2.0), 0.0));
		float ribs = smoothstep(0.003, 0.0012, footprint);
		float bloom = smoothstep(0.46, 0.58, 0.5 * broad + 0.5 * fine + 0.1 * (piece - 0.5));
		vec3 rusty = mix(rust_dark, rust_bright, smoothstep(0.35, 0.6, fine)) * (0.6 + 0.8 * speckle);
		albedo = mix(zinc * (0.55 + 0.6 * broad), rusty, bloom);
		rough = mix(0.48 + 0.2 * fine, 0.9, bloom);
		metal = 0.7 * (1.0 - bloom);
		albedo *= mix(0.72, 0.3 + 0.75 * ridge, ribs);
		height = 0.0011 * ridge * ribs;
		if (part == 5) {
			shade = 0.12;
			albedo *= 0.25;
			metal = 0.0;
		}
	}

	vec3 wn = normalize(mix(vec3(0.0, 0.5, 0.0), world_normal, mix(0.25, 1.0, round_it)));
	// The dirt climbs a third of the strand, not the 3 cm it climbs a stone.
	float above = UV2.x * 0.05 / (UV2.y * 2.0);
	float water;
	float occlusion = weather(albedo, rough, wn, world_pos, broad, fine, piece, 0.0, above, holds, water);
	NORMAL = bump(VERTEX, normal, height * (1.0 - 0.6 * water) * round_it);
	ALBEDO = albedo;
	METALLIC = metal * (1.0 - 0.5 * water);
	ROUGHNESS = rough;
	SPECULAR = mix(0.3, 0.5, water);
	AO = occlusion * shade;
	AO_LIGHT_AFFECT = 0.6;
}
