// Rubble fragments from AaaRubbleField: one material for every kind of piece. Per instance (MultiMesh custom
// data): x = kind (0 concrete, 1 plaster, 2 tile, 3 brick, 4 a slab of tiled screed), y = a random in 0..1, z = how deep the piece lies
// under the heap's surface (m), w = how high its middle lies above the ground there (m). Per instance colour: the finish (paint, glaze, clay, concrete grey). Per face
// (UV.x): 0 broken, 1 finished front, 2 back, 3 finished side. Self-contained: no textures needed; an optional
// scan normal map adds grain.
shader_type spatial;
render_mode depth_draw_opaque;

uniform sampler2D grain_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_grain_normal = false;
uniform float grain_size_m = 0.6;
uniform vec3 plaster_core : source_color = vec3(0.7, 0.68, 0.62);
uniform vec3 tile_biscuit : source_color = vec3(0.68, 0.58, 0.49);
uniform vec3 tile_adhesive : source_color = vec3(0.50, 0.49, 0.46);

varying vec3 world_pos;
varying vec3 world_normal;
varying vec3 local_pos;
varying flat float kind;
varying float piece_random;
varying float depth;
varying float above_ground;
varying float tag;
varying vec3 finish;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

vec3 bump(vec3 view_pos, vec3 view_normal, float height) {
	vec3 dpdx = dFdx(view_pos);
	vec3 dpdy = dFdy(view_pos);
	vec3 r1 = cross(dpdy, view_normal);
	vec3 r2 = cross(view_normal, dpdx);
	float det = dot(dpdx, r1);
	vec3 grad = sign(det) * (dFdx(height) * r1 + dFdy(height) * r2);
	return normalize(abs(det) * view_normal - grad);
}

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	local_pos = VERTEX;
	kind = INSTANCE_CUSTOM.x;
	piece_random = INSTANCE_CUSTOM.y;
	depth = INSTANCE_CUSTOM.z;
	tag = UV.x;
	above_ground = INSTANCE_CUSTOM.w + world_pos.y - MODEL_MATRIX[3].y;
	finish = to_linear(COLOR.rgb);
}

void fragment() {
	vec3 wn = normalize(world_normal);
	vec3 p = world_pos + piece_random * 17.0;
	float broad = fbm(p * 6.0);
	float fine = fbm(p * 45.0);
	float pits = smoothstep(0.66, 0.74, n3(p * 120.0));
	int k = int(kind + 0.5);
	bool broken = tag < 0.5;
	bool front = tag > 0.5 && tag < 1.5;
	bool back = tag > 1.5 && tag < 2.5;

	vec3 albedo;
	float rough;
	float height = 0.0;
	float spec = 0.5;
	if (k == 1) {  // plaster: paint on the front, chalky core at the breaks, a rough key coat behind
		float peeled = smoothstep(0.55, 0.62, fbm(p * 14.0) + 0.15 * piece_random);
		vec3 paint = finish * (0.88 + 0.22 * broad);
		vec3 core = plaster_core * (0.82 + 0.3 * fine);
		vec3 key_coat = vec3(0.52, 0.48, 0.42) * (0.75 + 0.5 * fine);
		albedo = front ? mix(paint, core, peeled) : (back ? key_coat : core);
		rough = front ? mix(0.6, 0.92, peeled) : 0.95;
		height = (fine - 0.5) * 0.0006 + (front ? peeled * 0.0004 : pits * -0.0008);
	} else if (k == 2) {  // tile: glaze on the front (and factory sides), biscuit at breaks, adhesive behind
		vec3 glaze = finish * (0.92 + 0.14 * broad);
		float crazing = smoothstep(0.48, 0.5, abs(n3(p * 60.0) - 0.5) + 0.48) * 0.25;
		albedo = (front || tag > 2.5) ? glaze * (1.0 - crazing) : (back ? tile_adhesive * (0.8 + 0.4 * fine) : tile_biscuit * (0.85 + 0.25 * fine));
		rough = (front || tag > 2.5) ? 0.08 + 0.1 * fine : 0.9;
		spec = (front || tag > 2.5) ? 0.6 : 0.35;
		height = (front || tag > 2.5) ? 0.0 : (fine - 0.5) * 0.0008 - pits * 0.0006;
	} else if (k == 3) {  // brick: fired skin with dark flashes and mortar left on it; brighter clay at breaks
		float flash = smoothstep(0.55, 0.8, fbm(p * 8.0));
		float mortar = smoothstep(0.62, 0.7, fbm(p * 11.0 + 5.0)) * (broken ? 0.0 : 1.0);
		vec3 skin = finish * mix(1.0, 0.55, flash) * (0.85 + 0.3 * fine);
		vec3 clay = finish * 1.25 * (0.85 + 0.3 * fine);
		albedo = mix(broken ? clay : skin, vec3(0.62, 0.6, 0.56) * (0.8 + 0.4 * fine), mortar);
		rough = 0.9;
		height = (fine - 0.5) * 0.0012 - pits * 0.001 + mortar * 0.0015;
	} else if (k == 4) {  // screed from a tiled floor or wall: tiles on the front, some lost, aggregate at the breaks
		vec2 on_front = vec2(local_pos.x * length(MODEL_MATRIX[0].xyz), local_pos.z * length(MODEL_MATRIX[2].xyz));
		vec2 cell = on_front / 0.1 + piece_random * 5.0;
		vec2 in_tile = abs(fract(cell) - 0.5);
		float gap = smoothstep(0.455, 0.48, max(in_tile.x, in_tile.y));
		float lost = step(0.68, h21(floor(cell) + floor(piece_random * 50.0)));
		vec3 mortar = vec3(0.4, 0.38, 0.34) * (0.7 + 0.5 * fine);
		vec3 glaze = finish * (0.75 + 0.35 * h21(floor(cell) + 3.0));
		float bare = max(gap, lost);
		float stones = smoothstep(0.6, 0.66, n3(p * 60.0));
		vec3 core = mix(vec3(0.33, 0.31, 0.28) * (0.75 + 0.4 * fine), mix(vec3(0.24), vec3(0.45, 0.42, 0.37), n3(p * 23.0)), stones);
		albedo = front ? mix(glaze, mortar, bare) : core;
		rough = front ? mix(0.18 + 0.15 * fine, 0.95, bare) : 0.93;
		height = front ? -bare * 0.002 + bare * (fine - 0.5) * 0.002 : (fine - 0.5) * 0.002 - pits * 0.0012 + stones * 0.0015;
	} else {  // concrete: grey paste, aggregate showing at the breaks
		float stones = smoothstep(0.6, 0.66, n3(p * 70.0));
		vec3 paste = finish * (0.82 + 0.3 * broad) * (0.9 + 0.2 * fine);
		vec3 aggregate = mix(vec3(0.42, 0.4, 0.37), vec3(0.7, 0.66, 0.6), n3(p * 23.0));
		albedo = broken ? mix(paste * 1.06, aggregate, stones) : paste;
		rough = 0.93;
		height = (fine - 0.5) * 0.0015 - pits * 0.0012 + (broken ? stones * 0.0012 : 0.0);
	}

	float water;
	float occlusion = weather(albedo, rough, wn, world_pos, broad, fine, piece_random, depth, above_ground, (k == 2 && !broken) ? 0.45 : 1.0, water);

	vec3 n = bump(VERTEX, NORMAL, height * (1.0 - 0.8 * water));
	if (use_grain_normal && !(k == 2 && (front || tag > 2.5))) {
		// World-space box projection (the fragment meshes carry no tangents): the scan's normal tilts the face
		// along the projected plane's own axes.
		vec3 a = abs(wn);
		bool up_facing = a.y > a.x && a.y > a.z;
		bool x_facing = !up_facing && a.x > a.z;
		vec2 uv = (up_facing ? world_pos.xz : (x_facing ? world_pos.zy : world_pos.xy)) / grain_size_m;
		vec3 t = x_facing ? vec3(0.0, 0.0, 1.0) : vec3(1.0, 0.0, 0.0);
		vec3 b = up_facing ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
		vec3 g = texture(grain_normal, uv + piece_random * 3.7).xyz * 2.0 - 1.0;
		n = normalize(n + (VIEW_MATRIX * vec4(t * g.x + b * g.y, 0.0)).xyz * 0.6 * (1.0 - 0.8 * water));
	}
	NORMAL = n;
	ALBEDO = albedo;
	ROUGHNESS = clamp(rough, 0.04, 1.0);
	SPECULAR = mix(spec * (1.0 - 0.7 * wetness), 0.5, water);  // the damp rest is dull: its pores are dark
	METALLIC = 0.0;
	AO = occlusion;
	AO_LIGHT_AFFECT = 0.6;
}
