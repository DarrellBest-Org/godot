#ifndef AAA_WALL_MARKS
#define AAA_WALL_MARKS
// Fine cracks and damp tide marks for any painted, plastered or concrete wall or ceiling. They lie on the caller's own
// surface: call wall_marks(), then wall_marks_apply() on its albedo and roughness, or blend the fields yourself.
// `uv` is in meters along the surface and up it, `pixel` the size of a pixel there; no textures, no uniforms.
//
// Cracks run along the borders of warped cells, only where a slow field lets them, so they start and stop; finer ones
// branch off beside them. Damp is a field that `run_off` raises (a wear volume's, or 0): inside it the wall is darker,
// most near the rim, and the rim keeps the brown line of salts a drying stain leaves, with an older one outside.

#include "res://addons/aaa_render/shaders/room_damage.gdshaderinc"

const float WALL_CRACK_SPACING = 1.3; // meters between the main cracks
const float WALL_CRACK_WIDTH = 0.0035; // of the widest one
const float WALL_CRACK_DEPTH = 0.006;
const float WALL_DAMP_SIZE = 1.5; // meters across a typical stain

struct WallMarks {
	float crack; // 0..1: how much of this pixel is open crack
	float depth; // meters below the surface, 0 outside cracks
	float damp;  // 0..1: how dark a stain is here
	float rim;   // 0..1: on the line a stain left when it dried
};

// Distance (in cells) to the nearest border between random cells.
float wall_cell_border(vec2 p) {
	vec2 base = floor(p);
	vec2 f = p - base;
	vec2 nearest = vec2(0.0);
	float best = 8.0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 o = vec2(float(x), float(y));
			vec2 r = o + vec2(room_hash(base + o), room_hash(base + o + 57.1)) - f;
			float d = dot(r, r);
			if (d < best) {
				best = d;
				nearest = r;
			}
		}
	}
	float border = 8.0;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			vec2 o = vec2(float(x), float(y));
			vec2 r = o + vec2(room_hash(base + o), room_hash(base + o + 57.1)) - f;
			vec2 between = r - nearest;
			if (dot(between, between) > 1e-5) {
				border = min(border, dot(0.5 * (nearest + r), normalize(between)));
			}
		}
	}
	return border;
}

// Share of a pixel a crack of this half width covers, at this distance from its middle: thinner than a pixel it fades
// instead of breaking up.
float wall_crack_cover(float from_middle, float half_width, float pixel) {
	float reach = max(half_width, pixel * 0.5);
	return smoothstep(reach + pixel * 0.5 + 1e-5, max(reach - pixel * 0.5, 0.0), from_middle) * min(1.0, half_width / reach);
}

WallMarks wall_marks(vec2 uv, float pixel, float cracks, float damp, float run_off, float seed) {
	WallMarks m = WallMarks(0.0, 0.0, 0.0, 0.0);
	vec2 p = uv + vec2(seed * 7.31, seed * 3.77);
	if (cracks > 0.0) {
		// Bent at arm's length and ragged at a finger's width.
		vec2 bend = vec2(room_fbm(p * 1.7), room_fbm(p * 1.7 + 31.0)) - 0.5;
		vec2 ragged = vec2(room_fbm(p * 17.0 + 5.0), room_fbm(p * 17.0 + 47.0)) - 0.5;
		vec2 q = p + bend * 0.55 * WALL_CRACK_SPACING + ragged * 0.05;
		float field = room_fbm(p * 0.95 / WALL_CRACK_SPACING + 11.0) + 0.08 * run_off;
		float open = smoothstep(0.0, 0.16, field - mix(0.70, 0.26, cracks));
		float along = 0.4 + 0.6 * room_noise(p * 5.0 + 71.0);
		float main_line = wall_cell_border(q / WALL_CRACK_SPACING) * WALL_CRACK_SPACING;
		m.crack = wall_crack_cover(main_line, 0.5 * WALL_CRACK_WIDTH * open * along, pixel);
		// Hairlines beside an open crack.
		float beside = open * smoothstep(0.28 * WALL_CRACK_SPACING, 0.0, main_line);
		if (beside > 0.0) {
			float fine_line = wall_cell_border(q * 4.3 / WALL_CRACK_SPACING + 19.0) * WALL_CRACK_SPACING / 4.3;
			m.crack = max(m.crack, wall_crack_cover(fine_line, 0.5 * WALL_CRACK_WIDTH * 0.4 * beside * along, pixel));
		}
		m.depth = m.crack * WALL_CRACK_DEPTH * open;
	}
	if (damp > 0.0) {
		// Taller than wide: water sinks.
		float field = room_fbm(p * vec2(1.4, 0.7) / WALL_DAMP_SIZE + 3.0) + (room_fbm(p * 7.0) - 0.5) * 0.09
				+ (room_noise(p * 45.0) - 0.5) * 0.008 + 0.30 * run_off;
		float level = field - mix(0.86, 0.42, damp);
		float mottle = room_fbm(p * 3.1 + 40.0);
		// Darkest just inside the rim, where the water stopped, patchy and paler further in.
		m.damp = smoothstep(0.0, 0.012, level) * (0.35 + 0.65 * exp(-max(level, 0.0) / 0.05)) * mix(0.55, 1.1, mottle);
		float soft = 0.004 + pixel * 0.5;
		float fresh = smoothstep(-soft, 0.0, level) * smoothstep(0.014, 0.001, level);
		float older = level + 0.045 + 0.05 * (mottle - 0.5);
		float old_rim = smoothstep(-soft, 0.0, older) * smoothstep(0.011, 0.0, older);
		m.rim = max(fresh, old_rim * 0.4) * smoothstep(0.15, 0.8, room_noise(p * 2.6 + 23.0));
		m.damp = max(m.damp, 0.10 * smoothstep(0.0, 0.02, older));
	}
	return m;
}

// porosity 0 (oil paint) .. 1 (bare plaster, concrete) scales how dark damp gets.
void wall_marks_apply(WallMarks m, float porosity, inout vec3 albedo, inout float roughness) {
	albedo *= mix(vec3(1.0), vec3(0.52, 0.43, 0.30), clamp(m.damp, 0.0, 1.0) * mix(0.55, 1.0, porosity));
	albedo *= mix(vec3(1.0), vec3(0.46, 0.31, 0.16), m.rim * 0.8);
	albedo *= 1.0 - 0.88 * m.crack;
	roughness = mix(roughness, max(roughness, 0.95), max(m.crack, m.rim * 0.5));
}

#endif
