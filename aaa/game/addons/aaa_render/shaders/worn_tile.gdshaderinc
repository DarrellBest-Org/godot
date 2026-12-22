#ifndef AAA_WORN_TILE
#define AAA_WORN_TILE
// Ceramic tile on any flat surface, each one sound, chipped, cracked, broken or fallen off its mortar bed. The plain
// function form of tile_surface.gdshaderinc, for shaders with their own coordinates and no wear volume: bathrooms,
// kitchens, hallways, and with `size` 0.025 to 0.05 small mosaic. See room_damage.gdshaderinc for the arguments.
//
// The maps are what `aaa tile-wear` writes: _shape and _look as arrays (filter_linear_mipmap_anisotropic,
// repeat_disable) and _grime (the same filter, repeat_enable), none of them source_color. `wall` is 1 on walls, where
// water leaves runs, and 0 on floors. dx and dy are dFdx(uv) and dFdy(uv), taken by the caller
// outside any branch. It covers the whole surface: coverage is always 1.

#include "res://addons/aaa_render/shaders/room_damage.gdshaderinc"

// Layers per state, in order (tilewear.STATES; tests/test_room_damage.py holds the two equal).
const int WORN_SOUND = 20;
const int WORN_CHIPPED = 12;
const int WORN_CRACKED = 12;
const int WORN_BROKEN = 12;
const int WORN_BED = 8;
const float WORN_FACE = 0.96;       // stored height of the glazed face
const float WORN_BED_DEPTH = 0.009; // face to the bottom of the bed
const float WORN_SLOPE_RANGE = 2.0;
const float WORN_GROUT_DEPTH = 0.0015;

struct WornTileLook {
	vec3 color_a; // linear; the glaze drifts between the two
	vec3 color_b;
	vec3 grout;
	float size;   // meters, tile and joint together
	float joint;  // meters
	float gloss;  // roughness of a clean glaze, 0.08 to 0.5
};

struct WornTileCell {
	vec4 shape; // slope xy, height, glaze
	vec4 look;  // cracks, tone, ceramic, roughness
	vec4 luck;
	float face; // 1 on the tile's square, 0 in the joint
	float gone; // 1 where the whole tile has fallen
};

// Above 0 the tile has fallen; the further below, the sounder. Smooth over several tiles, so losses are patches.
float worn_tile_level(vec2 at, float size, float wear, float seed) {
	float field = room_fbm(at * 1.1 + seed * 7.3) * 0.62 + room_fbm(at * 0.42 / max(size, 0.04) + seed * 3.1) * 0.38;
	return field - mix(0.90, 0.60, clamp(wear, 0.0, 1.0));
}

WornTileCell worn_tile_cell(sampler2DArray shape_layers, sampler2DArray look_layers, vec2 uv, vec2 dx, vec2 dy,
		float pixel, float wear, float seed, float size, float joint) {
	WornTileCell c;
	vec2 cell = floor(uv / size);
	vec2 key = cell + floor(seed * 17.0);
	c.luck = vec4(room_hash(key), room_hash(key + 17.3), room_hash(key * 1.31 + 41.7), room_hash(key * 0.77 + 93.1));
	vec2 middle = (cell + 0.5) * size;
	float level = worn_tile_level(middle, size, wear, seed) + (c.luck.x - 0.5) * 0.08;
	float stray = room_hash(key * 1.17 + 63.9);
	level = stray < 0.012 * wear * min(1.0, size / 0.08) ? 0.1 : level;
	int layer = int(c.luck.z * float(WORN_SOUND) * 0.999);
	c.gone = 0.0;
	if (level > 0.0) {
		layer = WORN_SOUND + WORN_CHIPPED + WORN_CRACKED + WORN_BROKEN + int(c.luck.z * float(WORN_BED) * 0.999);
		c.gone = 1.0;
	} else if (level > -0.045) { // the worst of them next to the hole
		float worst = clamp(1.0 + level / 0.045 + (c.luck.z - 0.5) * 0.5, 0.0, 0.999);
		layer = WORN_SOUND + WORN_CHIPPED + WORN_CRACKED + int(worst * float(WORN_BROKEN));
	} else if (level > -0.085 || stray > 1.0 - 0.10 * wear) {
		layer = WORN_SOUND + WORN_CHIPPED + int(c.luck.z * float(WORN_CRACKED) * 0.999);
	} else if (level > -0.13 || stray > 1.0 - 0.28 * wear) {
		layer = WORN_SOUND + int(c.luck.z * float(WORN_CHIPPED) * 0.999);
	}

	// A little off the grid and out of true, smaller by the joint.
	float width = size - joint;
	vec2 off = (c.luck.xy - 0.5) * joint * 0.45;
	vec2 q = uv - middle + off;
	vec2 inside = width * 0.5 - abs(q);
	float soft = max(0.0003, pixel * 0.6);
	c.face = smoothstep(-soft, soft, min(inside.x, inside.y));
	float far = smoothstep(0.35, 0.9, pixel / size);
	c.face = mix(c.face, (width / size) * (width / size), far);

	// One of eight ways to lay the same layer; slopes turn with it.
	vec2 signs = vec2(c.luck.y < 0.5 ? -1.0 : 1.0, c.luck.w < 0.5 ? -1.0 : 1.0);
	bool turned = c.luck.x < 0.5;
	vec2 t = clamp(q / width, -0.5, 0.5) * signs;
	vec2 gx = dx / width * signs;
	vec2 gy = dy / width * signs;
	vec3 at = vec3((turned ? t.yx : t) + 0.5, float(layer));
	c.shape = textureGrad(shape_layers, at, turned ? gx.yx : gx, turned ? gy.yx : gy);
	c.look = textureGrad(look_layers, at, turned ? gx.yx : gx, turned ? gy.yx : gy);
	vec2 slope = (c.shape.rg * 255.0 - 128.0) / 127.0;
	slope *= abs(slope) * WORN_SLOPE_RANGE;
	c.shape.rg = (turned ? slope.yx : slope) * signs;

	// Too far to tell tiles apart: the place's average, or whole tiles flicker as pixels cross them.
	if (far > 0.0) {
		float lost = smoothstep(-0.04, 0.04, worn_tile_level(uv, size, wear, seed)) * step(0.001, wear);
		c.shape = mix(c.shape, vec4(0.0, 0.0, WORN_FACE * mix(1.0, 0.25, lost), 1.0 - lost), far);
		c.look = mix(c.look, vec4(0.05, 0.5, 1.0 - lost, 0.5), far);
		c.luck = mix(c.luck, vec4(0.5), far);
		c.gone = mix(c.gone, lost, far);
	}
	return c;
}

float worn_tile_cover(float field, float amount, float soft) {
	float a = clamp(amount, 0.0, 1.0);
	return smoothstep(1.0 - a - soft, 1.0 - a + soft, field) * smoothstep(0.0, 0.02, a);
}

RoomDamage worn_tile(sampler2DArray shape_layers, sampler2DArray look_layers, sampler2D grime_map, WornTileLook tile,
		vec2 uv, vec2 dx, vec2 dy, float wall, float wear, float seed, vec3 eye) {
	float pixel = max(length(dx), length(dy));
	WornTileCell c = worn_tile_cell(shape_layers, look_layers, uv, dx, dy, pixel, wear, seed, tile.size, tile.joint);
	float side = 0.0;
	if (c.face * c.shape.b < 0.7 && pixel < 0.004) {
		// From the side the eye sees further under the near edge of a hole, or the cut side of the far tile.
		float below = max(WORN_FACE - c.shape.b, 0.0) / WORN_FACE * WORN_BED_DEPTH;
		float depth = mix(WORN_GROUT_DEPTH, below, max(c.face, c.gone)) * (1.0 - smoothstep(0.002, 0.004, pixel));
		c = worn_tile_cell(shape_layers, look_layers, uv - eye.xy / max(eye.z, 0.3) * depth, dx, dy, pixel, wear, seed,
				tile.size, tile.joint);
		side = smoothstep(0.55, 0.8, c.face * c.shape.b);
	}
	float ceramic = c.look.b * c.face;
	float glaze = c.shape.a * c.face * (1.0 - side);
	float joint = (1.0 - c.face) * (1.0 - 0.75 * c.gone);
	float below = mix(max(WORN_FACE - c.shape.b, 0.0) / WORN_FACE * WORN_BED_DEPTH, WORN_GROUT_DEPTH, joint);

	// The map covers 4 m and its V runs down a wall; every seed reads another part of it.
	vec2 at = vec2(uv.x, -uv.y) * 0.25 + fract(vec2(seed * 0.618, seed * 0.755));
	vec2 gx = vec2(dx.x, -dx.y) * 0.25;
	vec2 gy = vec2(dy.x, -dy.y) * 0.25;
	vec4 map = textureGrad(grime_map, at, gx, gy);
	vec4 wide = textureGrad(grime_map, at.yx * 0.39 + 0.23, gx.yx * 0.39, gy.yx * 0.39);
	float drift = textureLod(grime_map, at * 0.5 + 0.11, 5.0).r;
	float pits = map.a;
	vec3 tint = mix(tile.color_a, tile.color_b, clamp(drift * 0.6 + c.luck.z * 0.4, 0.0, 1.0));
	tint *= (1.0 + (c.luck.w - 0.5) * 0.22) * mix(0.84, 1.14, c.look.g);
	vec3 body = vec3(0.47, 0.38, 0.29) * mix(0.7, 1.2, c.look.g);
	vec3 mortar = vec3(0.30, 0.275, 0.235) * mix(0.4, 1.6, c.look.g) * mix(0.8, 1.15, pits);
	vec3 grout = tile.grout * mix(0.75, 1.15, pits);

	RoomDamage o;
	o.coverage = 1.0;
	o.albedo = mix(mortar, mix(body, tint, glaze / max(ceramic, 1e-3)), ceramic);
	o.albedo = mix(o.albedo, grout, joint);
	o.albedo = mix(o.albedo, body * 0.55, side);
	o.roughness = mix(0.92, tile.gloss * mix(0.7, 1.7, c.look.a), glaze);

	// Dirt sits in joints, cracks and hollows first, then spreads over the glaze as a film with a ragged edge.
	float low = clamp(0.8 * joint + 1.1 * c.look.r * ceramic + 0.3 * (1.0 - ceramic) * c.face, 0.0, 1.0);
	vec3 dirt = vec3(0.085, 0.066, 0.043) * mix(0.55, 1.4, wide.a * 0.5 + pits * 0.5);
	float field = map.r * 0.55 + wide.r * 0.45 + (pits - 0.5) * 0.10 + (c.luck.x - 0.5) * 0.05;
	float film = worn_tile_cover(field, wear * (0.26 + 0.34 * low), 0.035);
	float haze = worn_tile_cover(field, wear * 0.62, 0.20);
	o.albedo *= mix(vec3(1.0), vec3(0.62, 0.54, 0.42), haze * 0.8);
	o.albedo = mix(o.albedo, dirt, film * mix(0.66, 0.88, low));
	o.albedo *= mix(vec3(1.0), vec3(0.42, 0.38, 0.33), low * wear * (1.0 - film));
	// Where water ran down: tannin in streaks, and lime where it dried.
	float runs = map.g * 0.7 + textureGrad(grime_map, at * vec2(0.43, 0.31) + 0.57, gx * vec2(0.43, 0.31), gy * vec2(0.43, 0.31)).g * 0.3;
	float wet = smoothstep(0.45, 0.85, drift) * wear * wall;
	float run = worn_tile_cover(runs, wet * 0.55, 0.10);
	float lime = worn_tile_cover(map.g, wet * 0.16, 0.10) * (1.0 - run * 0.5);
	o.albedo *= mix(vec3(1.0), vec3(0.50, 0.41, 0.29), run * 0.8);
	o.albedo = mix(o.albedo, vec3(0.62, 0.59, 0.52) * mix(0.8, 1.1, pits), lime * 0.4);
	o.roughness = mix(o.roughness, 0.55, haze * glaze * 0.7);
	o.roughness = mix(o.roughness, 0.88, max(film, max(run * 0.6, lime)));

	o.height = -below - c.look.r * ceramic * 0.0008;
	o.ao = 1.0 - 0.45 * joint - 0.5 * smoothstep(0.002, WORN_BED_DEPTH, below) * (1.0 - joint);
	vec2 slope = c.shape.rg * c.face * (1.0 - side) * (1.0 - 0.6 * film);
	slope += (c.luck.zy - 0.5) * 0.022 * ceramic;
	o.normal = -slope / sqrt(1.0 + dot(slope, slope));
	// Detail smaller than a pixel widens the highlight instead of sparkling.
	o.roughness = sqrt(o.roughness * o.roughness + 0.03 * smoothstep(0.1, 1.0, pixel / tile.size));
	return o;
}

// Ready looks: 0 bathroom wall (off-white 108 mm), 1 kitchen wall (cream 100 mm), 2 green bath wall (108 mm),
// 3 white mosaic (25 mm), 4 floor (warm grey 300 mm).
WornTileLook worn_tile_look(int kind) {
	if (kind == 1) {
		return WornTileLook(vec3(0.62, 0.53, 0.36), vec3(0.55, 0.45, 0.29), vec3(0.32, 0.29, 0.24), 0.100, 0.0025, 0.16);
	}
	if (kind == 2) {
		return WornTileLook(vec3(0.27, 0.43, 0.34), vec3(0.20, 0.35, 0.28), vec3(0.36, 0.34, 0.29), 0.108, 0.002, 0.13);
	}
	if (kind == 3) {
		return WornTileLook(vec3(0.64, 0.63, 0.58), vec3(0.54, 0.53, 0.48), vec3(0.27, 0.25, 0.22), 0.025, 0.002, 0.30);
	}
	if (kind == 4) {
		return WornTileLook(vec3(0.36, 0.31, 0.25), vec3(0.28, 0.24, 0.19), vec3(0.20, 0.18, 0.15), 0.300, 0.005, 0.38);
	}
	return WornTileLook(vec3(0.68, 0.67, 0.61), vec3(0.60, 0.58, 0.51), vec3(0.40, 0.38, 0.33), 0.108, 0.002, 0.14);
}

#endif
