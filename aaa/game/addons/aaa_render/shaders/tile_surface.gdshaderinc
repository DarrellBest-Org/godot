// Worn ceramic tile on any flat surface: tiles laid slightly unevenly on a world-space grid, each sound, chipped,
// cracked, broken or gone, with the mortar bed behind, and dirt that follows the building's shape.
//
// The tile states and the grime come from the three images `aaa tile-wear` writes (tilewear.py); where the damage,
// run-off and grime go comes from the scene's wear volume (wear.gdshaderinc, `aaa wear`). Call tile_surface() with
// the world position and normal and the direction to the camera; it returns a finished dry surface. Without a wear
// volume the damage falls in patches from the grime map alone.

#include "res://addons/aaa_render/shaders/wear.gdshaderinc"
#include "res://addons/aaa_render/shaders/surface_filter.gdshaderinc"

// Layers per state, in order (tilewear.STATES; tests/test_tilewear.py holds the two equal).
const int TILE_SOUND = 20;
const int TILE_CHIPPED = 12;
const int TILE_CRACKED = 12;
const int TILE_BROKEN = 12;
const int TILE_BED = 8;
// Glazed face to the bottom of the mortar bed (tilewear.BED_DEPTH_M), and how slopes are stored.
const float TILE_BED_DEPTH = 0.009;
const float TILE_SLOPE_RANGE = 2.0;
const float TILE_FACE = 0.96;  // stored height of the glazed face: the room above it keeps the glaze's warp
const float TILE_GROUT_DEPTH = 0.002;

group_uniforms tile;
// Surfaces from `aaa tile-wear`. Without them every tile is whole and plain, and without the grime map clean.
uniform sampler2DArray tile_shape_layers : hint_default_black, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2DArray tile_look_layers : hint_default_black, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D tile_grime_map : hint_default_black, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float tile_grime_map_size = 4.0;
uniform float tile_size = 0.15;
uniform float grout_width = 0.003;
uniform vec3 tile_color_a : source_color = vec3(0.72, 0.78, 0.76);
uniform vec3 tile_color_b : source_color = vec3(0.60, 0.70, 0.70);
uniform vec3 grout_color : source_color = vec3(0.50, 0.48, 0.44);
// The clay under the glaze, and the mortar behind the tile.
uniform vec3 tile_body_color : source_color = vec3(0.62, 0.57, 0.50);
uniform vec3 tile_bed_color : source_color = vec3(0.51, 0.49, 0.45);
uniform float color_jitter : hint_range(0.0, 1.0) = 0.22;
uniform float glaze_roughness : hint_range(0.02, 1.0) = 0.16;
// How far a tile may sit out of level (radians) and off its grid (meters).
uniform float tile_tilt : hint_range(0.0, 0.05) = 0.012;
uniform float tile_offset : hint_range(0.0, 0.004) = 0.0008;
// Upward faces (a basin floor under wall tile of another kind) can use their own tile size and colours.
uniform bool floor_override = false;
uniform float floor_tile_size = 0.25;
uniform vec3 floor_color_a : source_color = vec3(0.82, 0.83, 0.79);
uniform vec3 floor_color_b : source_color = vec3(0.74, 0.76, 0.72);
// Lane lines on the floor faces: dark tile stripes running along X every lane_spacing m (0 = none).
uniform float lane_spacing = 0.0;
uniform float lane_width = 0.25;
uniform vec3 lane_color : source_color = vec3(0.12, 0.14, 0.16);

group_uniforms tile_wear;
// Roughly the share of the tiles that have gone where nothing attacks them; run-off, corners and the old waterline
// raise it. Broken and cracked tiles ring the holes.
uniform float tile_damage : hint_range(0.0, 1.0) = 0.12;
// Dirt film, run-off streaks and settlement cracks.
uniform float grime : hint_range(0.0, 1.0) = 0.5;
uniform vec3 grime_color : source_color = vec3(0.24, 0.21, 0.17);
// Soil trodden and washed onto floors: a scanned ground (albedo and OpenGL normal) that lies in the dirt film.
uniform sampler2D tile_soil_map : source_color, hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D tile_soil_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float tile_soil : hint_range(0.0, 1.0) = 0.0;
uniform float tile_soil_size = 1.6;
uniform float tile_streaks : hint_range(0.0, 1.5) = 1.0;
uniform float tile_settlement : hint_range(0.0, 1.0) = 0.5;
// World height of the old waterline; below it the tile is scaled and stained. Far below the room = none.
uniform float waterline = -100.0;
uniform vec3 algae_color : source_color = vec3(0.18, 0.24, 0.12);
group_uniforms;

struct TileSurface {
	vec3 albedo;
	float roughness;
	float relief;   // meters from the tile face: 0 on the glaze, negative in grout, chips, cracks and beds
	float porosity; // 0 glaze .. 1 grout, clay and mortar
	vec3 normal;    // world space, dry
};

// The plane a surface is tiled on: position in meters, and the world directions of its two axes.
struct TilePlane {
	vec2 p;
	vec3 u;
	vec3 v;
	bool up;
	vec2 shift;  // meters: where this wall reads the maps, so two facing walls do not wear alike
};

struct TileSample {
	vec4 shape;      // slope (per meter, on the plane's axes), height 0..1, glaze 0..1
	vec4 look;       // cracks, tone, ceramic, roughness
	float face;      // 1 on the tile's own square, 0 in the joint round it
	float below;     // meters under the tile face
	float far;       // 0 where tiles are seen one by one .. 1 where a pixel holds several
	float gone;      // 1 where the whole tile has fallen
	float cavity;    // how far this point sits below its surroundings, 0..1
	vec4 rnd;
	float lot;       // 0..1: which box this part of the wall came from
	float lane;      // 1 on a lane line (floors)
	float odd;       // 1 on a tile replaced from another box
};

vec4 tile_hash(vec2 cell) {
	return vec4(wear_hash(cell), wear_hash(cell + 17.3), wear_hash(cell * 1.31 + 41.7), wear_hash(cell * 0.77 + 93.1));
}

TilePlane tile_plane(vec3 world_pos, vec3 n) {
	vec3 a = abs(n);
	TilePlane plane;
	plane.up = a.y >= a.x && a.y >= a.z;
	if (plane.up) {
		plane.p = world_pos.xz;
		plane.u = vec3(1.0, 0.0, 0.0);
		plane.v = vec3(0.0, 0.0, 1.0);
	} else if (a.x >= a.z) {
		plane.p = vec2(world_pos.z, world_pos.y);
		plane.u = vec3(0.0, 0.0, 1.0);
		plane.v = vec3(0.0, 1.0, 0.0);
	} else {
		plane.p = world_pos.xy;
		plane.u = vec3(1.0, 0.0, 0.0);
		plane.v = vec3(0.0, 1.0, 0.0);
	}
	// Every wall and floor gets its own: by which way it faces and which 0.6 m slice of the world it stands in.
	float along = plane.up ? world_pos.y : (a.x >= a.z ? world_pos.x : world_pos.z);
	float facing = plane.up ? n.y : (a.x >= a.z ? n.x : n.z);
	float slice = floor((along + 0.137) / 0.6) + (facing < 0.0 ? 0.5 : 0.0);
	plane.shift = fract(vec2(slice * 0.618, slice * 0.755) + 0.2) * 40.0;
	return plane;
}

float tile_waterline_band(float y) {
	float from = y - waterline;
	return exp(-from * from / 0.02);
}

// The grime map's broad field at a fixed level of detail, or averaged over the pixel where that is wider: a far floor
// reads a level too fine for it as noise. `dx` and `dy`: how far uv moves across a pixel.
float tile_grime_over(vec2 uv, vec2 dx, vec2 dy, float lod) {
	dx *= surface_filter;
	dy *= surface_filter;
	float texel = exp2(lod) / float(textureSize(tile_grime_map, 0).x);
	float wide = max(length(dx), length(dy));
	if (wide <= texel) {
		return textureLod(tile_grime_map, uv, lod).r;
	}
	return textureGrad(tile_grime_map, uv, dx * max(1.0, texel / max(length(dx), 1e-6)), dy * max(1.0, texel / max(length(dy), 1e-6))).r;
}

// How worn a whole tile is: above 0 it has fallen, just below 0 it is broken, further below cracked, then sound.
// Smooth over several tiles, so holes are patches with ragged, broken rims.
// `rnd` 0.5 and `scatter` 0 give the place's own level, without this tile's luck.
// `dx` and `dy` are the pixel's reach on the plane where the level is asked for the place under the pixel; 0 for a tile.
float tile_wear_level(vec2 centre, vec3 world_centre, vec3 n, vec4 rnd, float scatter, vec2 dx, vec2 dy) {
	float broad = tile_grime_over(centre / (tile_grime_map_size * 2.7) + 0.37, dx / (tile_grime_map_size * 2.7), dy / (tile_grime_map_size * 2.7), 3.0);
	float local = tile_grime_over(centre.yx / (tile_grime_map_size * 0.8) + 0.71, dx.yx / (tile_grime_map_size * 0.8), dy.yx / (tile_grime_map_size * 0.8), 2.0);
	float field = broad * 0.62 + local * 0.38;
	Wear w = wear_at(world_centre, n);
	float wall = 1.0 - smoothstep(0.5, 0.8, abs(n.y));
	float attack = 1.0 + 0.6 * w.runoff * wall + mix(0.7, 0.3, wall) * w.crevice + 1.2 * w.edge + 1.5 * tile_waterline_band(world_centre.y) * wall;
	float amount = tile_damage * attack;
	// The sum of two uniform fields: this maps "amount" to about that share of the tiles. Capped: a wall keeps
	// enough of them to read as tiled.
	float level = field - (1.0 - min(0.72 * sqrt(amount), 0.42));
	return level + (rnd.x - 0.5) * 0.10 * scatter + step(rnd.y, 0.10 * amount) * 0.3 * scatter;
}

int tile_layer(float level, vec4 rnd, float stray) {
	if (tile_damage <= 0.0) {
		return int(rnd.z * float(TILE_SOUND) * 0.999);
	}
	if (level > 0.0) {
		return TILE_SOUND + TILE_CHIPPED + TILE_CRACKED + TILE_BROKEN + int(rnd.z * float(TILE_BED) * 0.999);
	}
	if (level > -0.07) {  // the worst of them next to the hole
		float worst = clamp(1.0 + level / 0.07 + (rnd.z - 0.5) * 0.5, 0.0, 0.999);
		return TILE_SOUND + TILE_CHIPPED + TILE_CRACKED + int(worst * float(TILE_BROKEN));
	}
	if (level > -0.14 || stray < 0.05) {
		return TILE_SOUND + TILE_CHIPPED + int(rnd.z * float(TILE_CRACKED) * 0.999);
	}
	if (level > -0.21 || stray < 0.14) {
		return TILE_SOUND + int(rnd.z * float(TILE_CHIPPED) * 0.999);
	}
	return int(rnd.z * float(TILE_SOUND) * 0.999);
}

// The tile laid in `cell`, as seen at `p` (its nearest edge, if p lies outside it).
TileSample tile_laid(vec2 cell, vec2 p, TilePlane plane, vec3 world_pos, vec3 n, float size, vec2 dx, vec2 dy, float footprint) {
	TileSample s;
	vec2 own = floor(plane.shift * 7.0);
	s.rnd = tile_hash(cell + own);
	s.odd = step(s.rnd.y, 0.035);
	// Tiles from one box sit together, so the shade drifts over a wall and only a little from tile to tile.
	s.lot = textureLod(tile_grime_map, (cell * size + plane.shift) / (tile_grime_map_size * 1.9) + 0.11, 4.0).r;
	s.lane = 0.0;
	if (lane_spacing > 0.0) {
		// Whole tiles only: test the tile's centre, so a stripe follows the grout lines.
		float centre_z = (cell.y + 0.5) * size;
		float from_lane = abs(fract(centre_z / lane_spacing + 0.5) - 0.5) * lane_spacing;
		s.lane = step(from_lane, lane_width * 0.5);
	}
	vec2 centre = (cell + 0.5) * size;
	vec3 world_centre = world_pos + plane.u * (centre.x - plane.p.x) + plane.v * (centre.y - plane.p.y);
	float level = tile_wear_level(centre + plane.shift, world_centre, n, s.rnd, 1.0, vec2(0.0), vec2(0.0));
	int layer = tile_layer(level, s.rnd, wear_hash((cell + own) * 1.17 + 63.9));
	s.gone = step(float(TILE_SOUND + TILE_CHIPPED + TILE_CRACKED + TILE_BROKEN), float(layer));

	// Position on the tile's own face: a little off its grid, a little turned, smaller by the joint.
	vec2 q = p - centre + (s.rnd.xy - 0.5) * 2.0 * tile_offset;
	float turn = (s.rnd.w - 0.5) * 2.0 * tile_offset / (size * 0.5);
	q += vec2(-q.y, q.x) * turn;
	float width = size - grout_width;
	vec2 t = q / width + 0.5;
	vec2 inside = (0.5 - abs(t - 0.5)) * width;
	float soft = max(0.0003, footprint * 0.6);
	s.face = smoothstep(-soft, soft, min(inside.x, inside.y));

	// One of eight ways to lay the same layer; slopes turn with it.
	vec2 c = clamp(t, 0.0, 1.0) - 0.5;
	vec2 gx = dx / width;
	vec2 gy = dy / width;
	float flip = s.rnd.y < 0.5 ? -1.0 : 1.0;
	bool turned = s.rnd.x < 0.5;
	float over = s.rnd.w < 0.5 ? -1.0 : 1.0;
	vec2 signs = vec2(flip, over);
	c *= signs;
	gx *= signs;
	gy *= signs;
	if (turned) {
		c = c.yx;
		gx = gx.yx;
		gy = gy.yx;
	}
	vec3 at = vec3(c + 0.5, float(layer));
	s.shape = textureGrad(tile_shape_layers, at, gx, gy);
	s.look = textureGrad(tile_look_layers, at, gx, gy);
	if (textureSize(tile_shape_layers, 0).x < 16) {  // no set given: Godot's 4 x 4 default
		s.shape = vec4(128.0 / 255.0, 128.0 / 255.0, TILE_FACE, 1.0);
		s.look = vec4(0.0, 0.5, 1.0, 0.5);
	}
	// Stored as a signed square root, so a glaze's faint warp survives eight bits; 128 is level.
	vec2 slope = (s.shape.rg * 255.0 - 128.0) / 127.0;
	slope *= abs(slope) * TILE_SLOPE_RANGE;
	if (turned) {
		slope = slope.yx;
	}
	s.shape.rg = slope * signs;
	float around = textureLod(tile_shape_layers, at, 4.5).b;
	s.cavity = clamp((around - s.shape.b) * 2.2, 0.0, 1.0);

	if (s.gone > 0.5) {
		// A hole is deepest-looking along the tiles still standing round it: they shade its rim.
		vec2 side = abs(q.x) > abs(q.y) ? vec2(sign(q.x), 0.0) : vec2(0.0, sign(q.y));
		vec2 next = cell + side;
		vec4 next_rnd = tile_hash(next + own);
		vec2 next_centre = (next + 0.5) * size;
		vec3 next_world = world_centre + (plane.u * side.x + plane.v * side.y) * size;
		float standing = 1.0 - smoothstep(-0.01, 0.0, tile_wear_level(next_centre + plane.shift, next_world, n, next_rnd, 1.0, vec2(0.0), vec2(0.0)));
		float rim = size * 0.5 - max(abs(q.x), abs(q.y));
		s.cavity = max(s.cavity, standing * exp(-max(rim, 0.0) / 0.007));
	}
	return s;
}

// The tiles under the pixel round `p`.
TileSample tile_sample(vec2 p, TilePlane plane, vec3 world_pos, vec3 n, float size, vec2 dx, vec2 dy, float footprint) {
	vec2 home = floor(p / size);
	TileSample s = tile_laid(home, p, plane, world_pos, n, size, dx, dy, footprint);
	s.far = smoothstep(0.35, 0.9, footprint / size);
	vec2 reach = sqrt(dx * dx + dy * dy) * surface_filter / size;  // tiles a pixel covers, per axis
	if (surface_filter > 0.0) {
		// The joints' true share of the pixel. The step in tile_laid widens every joint by the pixel's longer side, so
		// far floors went dark and beat against the pixel grid. Up close the tile's own crooked edge stays.
		vec2 joints = vec2(line_coverage(p.x / size, grout_width / size, reach.x), line_coverage(p.y / size, grout_width / size, reach.y));
		s.face = mix(s.face, (1.0 - joints.x) * (1.0 - joints.y), smoothstep(0.001, 0.004, footprint * surface_filter));
		// Every tile has its own shade, damage and tilt. A pixel over a joint lies on up to two tiles each way: average
		// those by the share it has of each.
		vec2 low = floor(p / size - 0.5 * reach);
		vec2 high = floor(p / size + 0.5 * reach);
		if (s.far < 1.0 && any(notEqual(low, high))) {
			vec2 share = clamp((p / size + 0.5 * reach - high) / max(reach, vec2(1e-5)), 0.0, 1.0) * step(low + 0.5, high);
			TileSample sum = s;
			sum.shape = vec4(0.0);
			sum.look = vec4(0.0);
			sum.rnd = vec4(0.0);
			sum.gone = 0.0;
			sum.cavity = 0.0;
			sum.lot = 0.0;
			sum.lane = 0.0;
			sum.odd = 0.0;
			for (int i = 0; i < 4; i++) {
				vec2 pick = vec2(float(i & 1), float(i >> 1));
				vec2 part = mix(1.0 - share, share, pick);
				float weight = part.x * part.y;
				if (weight <= 0.0) {
					continue;
				}
				vec2 cell = mix(low, high, pick);
				TileSample one = s;
				if (any(notEqual(cell, home))) {
					one = tile_laid(cell, p, plane, world_pos, n, size, dx, dy, footprint);
				}
				sum.shape += weight * one.shape;
				sum.look += weight * one.look;
				sum.rnd += weight * one.rnd;
				sum.gone += weight * one.gone;
				sum.cavity += weight * one.cavity;
				sum.lot += weight * one.lot;
				sum.lane += weight * one.lane;
				sum.odd += weight * one.odd;
			}
			s = sum;
		}
	} else {
		// Joints thinner than a pixel become the average they cover, instead of a moire.
		float covered = (size - grout_width) / size;
		s.face = mix(s.face, covered * covered, s.far);
	}
	if (s.far > 0.0) {
		// Too far to tell tiles apart: what this place holds on average, or whole tiles flicker as pixels cross them.
		float lost = tile_damage > 0.0 ? smoothstep(-0.10, 0.05, tile_wear_level(p + plane.shift, world_pos, n, vec4(0.5), 0.0, dx, dy)) : 0.0;
		s.shape = mix(s.shape, vec4(0.0, 0.0, TILE_FACE * mix(1.0, 0.25, lost), 1.0 - lost), s.far);
		s.look = mix(s.look, vec4(0.05, 0.5, 1.0 - lost, 0.5), s.far);
		s.rnd = mix(s.rnd, vec4(0.5), s.far);
		s.gone = mix(s.gone, lost, s.far);
		s.cavity *= 1.0 - s.far;
		if (surface_filter > 0.0) {
			// The shade and the lane lines of whole tiles are steps too: here the place's own instead.
			float drift = tile_grime_map_size * 1.9;
			s.lot = mix(s.lot, tile_grime_over((p - 0.5 * size + plane.shift) / drift + 0.11, dx / drift, dy / drift, 4.0), s.far);
			if (lane_spacing > 0.0) {
				s.lane = mix(s.lane, line_coverage(p.y / lane_spacing, lane_width / lane_spacing, reach.y * size / lane_spacing), s.far);
			}
			s.odd *= 1.0 - s.far;
		} else {
			s.odd = step(s.rnd.y, 0.035);
		}
	}
	s.below = max(TILE_FACE - s.shape.b, 0.0) / TILE_FACE * TILE_BED_DEPTH;
	return s;
}

float tile_cover(float field, float amount, float soft) {
	float a = clamp(amount, 0.0, 1.0);
	return smoothstep(1.0 - a - soft, 1.0 - a + soft, field) * smoothstep(0.0, 0.02, a);
}

TileSurface tile_surface(vec3 world_pos, vec3 world_normal, vec3 to_eye) {
	vec3 n = normalize(world_normal);
	TilePlane plane = tile_plane(world_pos, n);
	bool floor_face = floor_override && plane.up && n.y > 0.7;
	float size = floor_face ? floor_tile_size : tile_size;
	vec2 dx = dFdx(plane.p);
	vec2 dy = dFdy(plane.p);
	float footprint = max(length(dx), length(dy));

	TileSample s = tile_sample(plane.p, plane, world_pos, n, size, dx, dy, footprint);
	float raised = s.face * s.shape.b;
	// Depth: from the side, the eye sees further under the near edge of a hole, or the cut side of the far tile.
	float side_wall = 0.0;
	if (raised < 0.7 && footprint < 0.004) {
		float facing = max(dot(to_eye, n), 0.3);
		vec2 lean = vec2(dot(to_eye, plane.u), dot(to_eye, plane.v)) / facing;
		float depth = mix(TILE_GROUT_DEPTH, s.below, max(s.face, s.gone));
		depth *= 1.0 - smoothstep(0.002, 0.004, footprint);  // fades out before the lookup stops
		TileSample deeper = tile_sample(plane.p - lean * depth, plane, world_pos, n, size, dx, dy, footprint);
		side_wall = smoothstep(0.55, 0.8, deeper.face * deeper.shape.b);
		s = deeper;
	}

	float glaze = s.shape.a * s.face * (1.0 - side_wall);
	float ceramic = s.look.b * s.face;
	float joint = (1.0 - s.face) * (1.0 - s.gone * 0.75);

	// --- clean surface -------------------------------------------------------------------------------------------
	vec2 map_uv = (plane.p + plane.shift) / tile_grime_map_size;
	map_uv.y = plane.up ? map_uv.y : -map_uv.y;  // the map's V runs down a wall
	vec4 map = texture(tile_grime_map, map_uv);
	vec4 wide = texture(tile_grime_map, map_uv.yx * 0.39 + 0.23);
	float pits = map.a;

	float shade = clamp(s.lot * 0.65 + s.rnd.z * 0.35, 0.0, 1.0);
	vec3 tint = floor_face ? mix(floor_color_a, floor_color_b, shade) : mix(tile_color_a, tile_color_b, shade);
	if (floor_face) {
		tint = mix(tint, lane_color, s.lane);
	}
	// The odd tile was replaced from another box, and the glaze is never one flat colour.
	tint *= 1.0 + (s.rnd.w - 0.5) * 2.0 * color_jitter;
	tint = mix(tint, vec3(dot(tint, vec3(0.3, 0.6, 0.1))) * vec3(1.12, 1.04, 0.86), s.odd * 0.6);
	tint *= mix(0.72, 1.24, s.look.g);
	vec3 body = tile_body_color * mix(0.7, 1.2, s.look.g);
	vec3 mortar = tile_bed_color * mix(0.35, 1.7, s.look.g) * mix(0.8, 1.15, pits);
	// Clay and mortar left open for years take up dirt the glaze sheds.
	vec3 soiled = grime_color / max(max(grime_color.r, grime_color.g), max(grime_color.b, 1e-3));
	body *= mix(vec3(1.0), soiled * 0.55, 0.7 * grime);
	mortar *= mix(vec3(1.25), soiled * 0.45, smoothstep(0.3, 0.95, wide.r) * grime);
	vec3 grout = grout_color * mix(0.75, 1.15, pits);

	TileSurface o;
	o.albedo = mix(mortar, mix(body, tint, glaze / max(ceramic, 1e-3)), ceramic);
	o.albedo = mix(o.albedo, grout, joint);
	o.albedo = mix(o.albedo, body * 0.55, side_wall);
	o.roughness = mix(0.92, glaze_roughness * mix(0.7, 1.7, s.look.a), glaze);
	o.porosity = 1.0 - glaze;
	float below = mix(s.below, TILE_GROUT_DEPTH, joint);
	o.relief = -below - s.look.r * ceramic * 0.0008;

	// --- what the building did to it -----------------------------------------------------------------------------
	Wear w = wear_at(world_pos, n);
	float wall = 1.0 - smoothstep(0.5, 0.8, abs(n.y));

	// A settlement crack runs on across tiles and joints alike, where the building has moved.
	float moved = smoothstep(1.0 - tile_settlement * 0.8, 1.05 - tile_settlement * 0.8, wide.r);
	float half_width = 0.0014 + footprint * 0.4;
	float split = smoothstep(1.0 - half_width / (0.006 * tile_grime_map_size) * 2.0, 1.0, map.b) * moved;
	split *= min(1.0, 0.0028 / footprint);
	o.albedo *= 1.0 - 0.85 * split;
	o.relief -= 0.003 * split;
	o.roughness = mix(o.roughness, 0.95, split);
	o.porosity = max(o.porosity, split);

	// Dirt lies in joints, cracks and hollows first, then spreads over the glaze as a film with flaking edges.
	float low = clamp(0.55 * joint + 0.9 * s.look.r * ceramic + 0.5 * s.cavity + 0.15 * (1.0 - ceramic) * s.face, 0.0, 1.0);
	float film_field = map.r * 0.55 + wide.r * 0.45 + (pits - 0.5) * 0.10 + (s.rnd.x - 0.5) * 0.05;
	float film_amount = grime * (0.34 + 0.75 * w.crevice + 0.35 * w.runoff * wall) + 0.30 * grime * low;
	// A glazed wall sheds most of it: the film thins out and never closes over, however sheltered the wall is.
	float sheds = wall * glaze;
	film_amount = min(film_amount, mix(1.0, 0.38, sheds));
	float film = tile_cover(film_field, film_amount, 0.035);
	float haze = tile_cover(film_field, film_amount + 0.22 * smoothstep(0.0, 0.1, grime), 0.20);
	vec3 dirt = grime_color * mix(0.55, 1.25, wide.a * 0.5 + pits * 0.5);
	o.albedo = mix(o.albedo, o.albedo * mix(vec3(1.0), soiled * 0.32, 0.8), haze * mix(0.75, 0.5, sheds));
	o.albedo = mix(o.albedo, dirt, film * mix(0.72, 0.88, low) * mix(1.0, 0.7, sheds));
	// On floors the film thickens to soil: banked against walls, thin and broken in the open.
	float soil = 0.0;
	vec2 soil_slope = vec2(0.0);
	if (tile_soil > 0.0 && plane.up && n.y > 0.7) {
		float soil_amount = tile_soil * (0.32 + 0.9 * w.crevice) + 0.25 * tile_soil * low;
		soil = tile_cover(wide.r * 0.6 + map.r * 0.4 + (pits - 0.5) * 0.12, soil_amount, 0.045);
		vec3 ground = texture(tile_soil_map, plane.p / tile_soil_size).rgb;
		o.albedo = mix(o.albedo, ground * 0.85, soil * 0.94);
		vec2 bend = texture(tile_soil_normal, plane.p / tile_soil_size).xy * 2.0 - 1.0;
		soil_slope = vec2(-bend.x, bend.y) * 0.9 * soil;
	}
	o.roughness = mix(o.roughness, 0.55, haze * glaze * 0.6);
	o.roughness = mix(o.roughness, 0.88, max(film, soil));
	o.relief = mix(o.relief, -0.0005, soil * 0.7);
	o.albedo *= 1.0 - 0.75 * s.cavity;
	o.albedo *= mix(vec3(1.0), vec3(0.42, 0.38, 0.33), clamp(low * grime * 1.1, 0.0, 1.0) * (1.0 - film));

	// Run-off: tannin and soot in streaks below openings, with lime left where the water dried.
	if (wall > 0.0) {
		float runs = map.g * 0.7 + texture(tile_grime_map, map_uv * vec2(0.43, 0.31) + 0.57).g * 0.3;
		float run = tile_cover(runs, tile_streaks * w.runoff * 0.6, 0.10) * wall;
		float rust = tile_cover(texture(tile_grime_map, map_uv * vec2(0.83, 0.6) + vec2(0.31, 0.13)).g,
				tile_streaks * w.rust * 0.6, 0.12) * wall;
		float lime = tile_cover(texture(tile_grime_map, map_uv * vec2(1.3, 0.7) + vec2(0.77, 0.4)).g,
				tile_streaks * w.runoff * 0.22, 0.10) * wall;
		o.albedo = mix(o.albedo, o.albedo * wear_runoff_color * 0.9 + dirt * 0.12, run * 0.85);
		o.albedo = mix(o.albedo, vec3(0.70, 0.67, 0.60) * mix(0.8, 1.1, pits), lime * 0.55);
		o.albedo = mix(o.albedo, o.albedo * 0.45 + wear_rust_color * 0.42, rust * 0.75);
		o.roughness = mix(o.roughness, 0.78, max(max(run, rust) * 0.7, lime));

		// The old waterline: scale in several thin rings where the level stood, algae and silt stain below it.
		float under = smoothstep(waterline + 0.02, waterline - 0.05, world_pos.y);
		// Each ring wanders and breaks up: scale only survives where nothing has run over it since.
		float from = world_pos.y - waterline + (map.r - 0.5) * 0.05 + (runs - 0.5) * 0.03;
		float lower = from + 0.15 + 0.05 * wide.r;
		float rings = exp(-from * from / 0.0008) + 0.5 * exp(-lower * lower / 0.0010);
		rings *= smoothstep(0.35, 0.9, wide.r * 0.6 + pits * 0.4) * (1.0 - 0.7 * run) * wall;
		float bloom = tile_cover(map.r * 0.4 + runs * 0.6, 0.42 + 0.5 * w.crevice, 0.18) * under * wall;
		o.albedo = mix(o.albedo, algae_color * mix(0.35, 1.0, pits), bloom * 0.6);
		o.albedo = mix(o.albedo, vec3(0.66, 0.62, 0.52), rings * 0.5);
		o.roughness = mix(o.roughness, 0.86, max(bloom * 0.8, rings));
	}
	else {
		// Rust drips off metal overhead and dries on the floor in rounded marks.
		float drip = tile_cover(map.a * 0.35 + map.r * 0.65, w.rust * 0.5, 0.08) * smoothstep(0.7, 0.95, n.y);
		o.albedo = mix(o.albedo, o.albedo * 0.5 + wear_rust_color * 0.3, drip * 0.7);
		o.roughness = mix(o.roughness, 0.8, drip * 0.7);
	}
	o.porosity = clamp(max(o.porosity, max(film * 0.8, soil)), 0.0, 1.0);

	// --- normal --------------------------------------------------------------------------------------------------
	vec2 slope = s.shape.rg * s.face * (1.0 - film * 0.6) * (1.0 - side_wall) * (1.0 - soil * 0.85);
	slope += (s.rnd.zy - 0.5) * 2.0 * tile_tilt * ceramic * (1.0 - soil);
	slope += soil_slope;
	o.normal = normalize(n - plane.u * slope.x - plane.v * slope.y);
	// Detail smaller than a pixel widens the highlight instead of sparkling.
	float lost = smoothstep(0.1, 1.0, footprint / size);
	o.roughness = sqrt(o.roughness * o.roughness + lost * 0.03);
	return o;
}
