// Corrugated cardboard from litter_card.gd: brown liner over flutes that show as faint stripes, stand open where the
// liner tore off, and as waves between the liners on a cut edge. INSTANCE_CUSTOM: rgb = the board's colour (sRGB), a = random.
// Vertex colours and UVs: see litter_card.gd.
shader_type spatial;
render_mode cull_disabled;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2DArray print : filter_linear_mipmap_anisotropic, repeat_disable;
// Distance between two flutes (m).
uniform float flute = 0.0076;
// Share of the pieces with parcel tape or handling marks still on.
uniform float marked : hint_range(0.0, 1.0) = 0.6;

varying vec3 world_pos;
varying vec3 world_normal;
varying float above;
varying flat vec4 piece;

void vertex() {
	piece = INSTANCE_CUSTOM;
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	above = VERTEX.y;
}

void fragment() {
	float random = piece.a;
	vec3 board = to_linear(piece.rgb);
	bool edge = COLOR.r > 0.9;
	bool inside = COLOR.r > 0.25 && !edge;
	vec3 at = vec3(UV, random * 17.0 + COLOR.r * 5.0);
	float broad = fbm(world_pos * 7.0 + random * 13.0);
	float fine = fbm(world_pos * 110.0);
	float seen = smoothstep(flute * 0.6, flute * 0.2, max(fwidth(UV.x), fwidth(UV.y) * (edge ? 0.004 : 1.0)));  // flutes too small to see fade
	vec3 albedo;
	float rough = 0.88;
	float height = 0.0;
	float shade = 1.0;
	if (edge) {
		float through = UV.y;
		if (COLOR.b > 0.5) {  // cut across the flutes: a wave of paper between two liners, dark holes either side
			float crushed = 0.8 - 0.45 * COLOR.g * n3(at * vec3(60.0, 0.0, 1.0));
			float wave = 0.5 + 0.36 * crushed * sin(6.28318 * UV.x / flute);
			float slope = 1.0 + 1.2 * abs(cos(6.28318 * UV.x / flute));
			float paper = smoothstep(0.11 * slope, 0.05 * slope, abs(through - wave));
			paper = max(paper, max(smoothstep(0.17, 0.11, through), smoothstep(0.83, 0.89, through)));
			paper = mix(0.55, paper, seen);
			albedo = board * mix(0.22, 0.95, paper) * (0.85 + 0.3 * fine);
			shade = mix(0.6, 1.0, paper);
		} else {  // along a flute: two liners with a slot, mostly pinched shut
			float slot = smoothstep(0.2, 0.3, through) * smoothstep(0.8, 0.7, through) * smoothstep(0.3, 0.6, n3(at * vec3(25.0, 0.0, 1.0)));
			albedo = board * mix(0.95, 0.25, slot) * (0.8 + 0.4 * fine);
			shade = 1.0 - 0.5 * slot;
		}
	} else {
		// Kraft paper: long pale and dark fibres, the flutes behind it faintly showing.
		float fibres = fbm(vec3(UV.x * 90.0, UV.y * 420.0, random * 3.0));
		float specks = smoothstep(0.66, 0.74, n3(vec3(UV * vec2(500.0, 900.0), random)));
		float stripe = sin(6.28318 * UV.x / flute);
		albedo = board * (0.86 + 0.28 * fibres) * (1.0 - 0.35 * specks * smoothstep(0.0022, 0.0009, length(fwidth(UV)))) * (1.0 - 0.03 * seen * stripe);
		albedo *= inside ? 0.88 : 1.0;
		height = 0.00005 * stripe * seen + 0.0002 * fine;
		// The liner has come off behind a tear, in a ragged patch: bare flutes, paler, with deep shade between them.
		float peeled = smoothstep(0.0, 0.05, COLOR.g * 0.75 - 0.25 - 0.55 * (fbm(at * vec3(26.0, 9.0, 1.0)) - 0.35));
		float ridge = 0.5 + 0.5 * stripe;
		albedo = mix(albedo, board * mix(1.0, mix(0.45, 1.2, ridge), seen) * (0.8 + 0.4 * fine), peeled);
		height = mix(height, 0.0016 * ridge * seen, peeled);
		shade = mix(1.0, mix(1.0, 0.55 + 0.45 * ridge, seen), peeled);
		if (!inside && UV2.x > -0.5 && fract(random * 9.1) < marked) {
			float worn = smoothstep(0.35, 0.5, fbm(at * vec3(35.0, 35.0, 1.0) + 5.0) + 0.12);
			float ink = 1.0 - texture(print, vec3(UV2, 4.0)).r;
			albedo = mix(albedo, vec3(0.02, 0.018, 0.016), ink * worn * 0.75 * (1.0 - peeled));
			// Parcel tape along the middle: smoother, yellower, lifting in places.
			float tape = smoothstep(0.0252, 0.0246, abs(UV.y - 0.13)) * step(0.4, fract(random * 31.0)) * (1.0 - peeled);
			tape *= step(0.3, n3(at * vec3(5.0, 1.0, 1.0)));
			albedo = mix(albedo, albedo * vec3(0.86, 0.74, 0.52), tape);
			rough = mix(rough, 0.34, tape);
		}
		// Scuffs and bent spots break the paper paler.
		float scuff = smoothstep(0.62, 0.72, fbm(at * vec3(18.0, 60.0, 1.0) + 21.0));
		albedo = mix(albedo, albedo * 1.35, scuff * 0.5);
	}
	// Water got into it from below and in spots, and dried with a dark rim.
	float pool = fbm(world_pos * 5.0 + random * 29.0) + 0.22 * smoothstep(0.06, 0.0, above);
	float stained = smoothstep(0.55, 0.66, pool);
	float tide = smoothstep(0.014, 0.0, abs(pool - 0.585)) * smoothstep(0.35, 0.6, fine + 0.5 * broad);
	albedo *= mix(1.0, 0.6, stained * soiling) * mix(1.0, 0.72, tide * soiling);
	vec3 wn = normalize(world_normal) * (FRONT_FACING ? 1.0 : -1.0);
	float water;
	// A flat sheet of board is all "foot": only its sides and what faces down take the caked soil of the floor.
	float foot = above + 0.05 * smoothstep(0.2, 0.7, wn.y);
	float occlusion = weather(albedo, rough, wn, world_pos, broad, fine, random, 0.0, foot, 0.6, water);
	NORMAL = bump(VERTEX, NORMAL, height * (1.0 - 0.5 * water));
	ALBEDO = albedo;
	ROUGHNESS = max(rough, mix(0.0, 0.32, water));  // board drinks its water: damp, never a mirror
	SPECULAR = 0.35;
	AO = occlusion * shade;
	AO_LIGHT_AFFECT = 0.6;
}
