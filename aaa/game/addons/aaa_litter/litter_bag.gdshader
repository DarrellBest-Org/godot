// The film of a tied rubbish bag (bags/litter_bags.glb). `normals` holds the full simulated folds, in the bag's own space,
// one tile a bag, and in its alpha how far the film hangs off the rubbish. Pale film is see-through where it lies on
// something and milky where it hangs loose or is seen edge on; black film is all reflection. The bag is opaque to the
// renderer: what shows inside is painted on, so nothing needs sorting. INSTANCE_CUSTOM: rgb = the film (sRGB), a = random.
shader_type spatial;
render_mode cull_disabled;  // the short end above the tie shows its inside

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2D normals : filter_linear_mipmap_anisotropic, repeat_enable;
// Which tile of `normals`, of how many.
uniform float tile = 0.0;
uniform float tiles = 4.0;
uniform float film_roughness : hint_range(0.0, 1.0) = 0.3;

varying vec3 world_pos;
varying vec3 body_pos;
varying float above;
varying flat vec4 piece;

void vertex() {
	piece = INSTANCE_CUSTOM;
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	body_pos = VERTEX;
	above = VERTEX.y;
	if (IN_SHADOW_PASS) {
		// The folds are as fine as the shadow map's texels: a little inside itself the bag throws no speckled shade on its film.
		VERTEX -= NORMAL * 0.004;
	}
}

// Rubbish seen through film: dull lumps, now and then a scrap with a colour of its own.
vec3 rubbish(vec3 p, float random) {
	vec3 bent = p + 0.05 * vec3(n3(p * 19.0), n3(p * 19.0 + 7.0), n3(p * 19.0 + 13.0));
	vec2 lump = stone_at(bent * 9.0 + random * 40.0);
	float pick = lump.y;
	vec3 dull = mix(vec3(0.03, 0.026, 0.022), vec3(0.2, 0.16, 0.12), pick);
	vec3 bright = pick > 0.86 ? vec3(0.34, 0.21, 0.04) : (pick > 0.74 ? vec3(0.03, 0.07, 0.16) : (pick > 0.6 ? vec3(0.4, 0.38, 0.34) : dull));
	return mix(vec3(0.075, 0.07, 0.065), bright, smoothstep(-0.06, 0.05, lump.x)) * (0.5 + 0.9 * fbm(p * 60.0));
}

void fragment() {
	float random = piece.a;
	vec3 film = to_linear(piece.rgb);
	float pale = smoothstep(0.03, 0.18, dot(film, vec3(0.333)));
	vec4 fold = texture(normals, vec2(UV.x, (tile + clamp(UV.y, 0.004, 0.996)) / tiles));
	vec3 own = normalize(fold.rgb * 2.0 - 1.0);
	vec3 wn = normalize(mat3(MODEL_MATRIX) * own) * (FRONT_FACING ? 1.0 : -1.0);
	vec3 normal = normalize((VIEW_MATRIX * vec4(wn, 0.0)).xyz);
	float facing = clamp(dot(normal, VIEW), 0.0, 1.0);
	float broad = fbm(world_pos * 9.0 + random * 7.0);
	float fine = fbm(world_pos * 90.0);
	// Crinkles too small for the simulation: short sharp ridges running with the folds.
	float ridges = 1.0 - abs(2.0 * n3(vec3(UV.x * 95.0 + 5.0 * broad, UV.y * 30.0, random * 9.0)) - 1.0);
	float small = 1.0 - abs(2.0 * n3(body_pos * 85.0 + 3.0) - 1.0);
	float height = 0.0009 * ridges * ridges * ridges + 0.0006 * small * small;

	// Milky: loose film, two layers in the gathers near the tie, and the long way through it at a grazing angle.
	float slack = fold.a;
	float gathers = smoothstep(0.72, 0.84, UV.y);
	float haze = clamp(0.10 + 0.9 * smoothstep(0.03, 0.55, slack) + 0.45 * gathers + 0.85 * pow(1.0 - facing, 1.5) + 0.22 * (ridges - 0.4) + 0.1 * (broad - 0.45), 0.0, 1.0);
	vec3 clear = mix(rubbish(body_pos, random), film * (0.62 + 0.2 * ridges), haze);
	vec3 albedo = mix(film * (0.8 + 0.4 * ridges), clear, pale);
	float rough = film_roughness + 0.12 * fine + 0.08 * (broad - 0.5) - 0.08 * pale;

	float water;
	float occlusion = weather(albedo, rough, wn, world_pos, broad, fine, random, 0.0, above, 0.28, water);
	// Tilted against the mesh's own normal: against the map's, which leans far off the mesh in a fold, `bump` breaks up.
	NORMAL = normalize(normal + bump(VERTEX, NORMAL, height * (1.0 - 0.4 * water)) - NORMAL);
	ALBEDO = albedo;
	ROUGHNESS = rough;
	SPECULAR = 0.6;
	// Deep in a fold the sky does not reach.
	AO = occlusion;
	AO_LIGHT_AFFECT = 0.5;
}
