#ifndef AAA_BROKEN_DRYWALL
#define AAA_BROKEN_DRYWALL
// Holes broken through a stud wall: drywall with torn paper round the hole, or (lath) plaster on wooden laths, then
// the studs and the far side of the cavity, at their real depths. See room_damage.gdshaderinc for the arguments.

#include "res://addons/aaa_render/shaders/room_damage.gdshaderinc"

const float DRYWALL_BOARD = 0.0127;
const float DRYWALL_PLASTER = 0.019;
const float DRYWALL_CAVITY = 0.089;
const float DRYWALL_STUD_SPACING = 0.406;
const float DRYWALL_STUD_WIDTH = 0.038;
const float DRYWALL_LATH_PITCH = 0.0445;
const float DRYWALL_LATH_WIDTH = 0.036;
const float DRYWALL_LATH = 0.006;
const float DRYWALL_CELL = 1.25; // at most one hole starts in each square of this size

// Meters to the rim of the nearest hole, negative inside (x), and the direction away from its middle (yz).
vec3 drywall_rim(vec2 uv, float wear, float seed) {
	vec2 at = uv / DRYWALL_CELL;
	vec2 base = floor(at);
	float ragged = room_facets(uv * 1.9 + seed) * 0.115 + room_facets(uv * 5.3 + seed * 1.3) * 0.045
			+ room_facets(uv * 17.0 + seed * 1.7) * 0.012
			+ (room_noise(uv * 90.0) - 0.5) * 0.005;
	vec3 best = vec3(10.0, 0.0, 1.0);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 cell = base + vec2(float(x), float(y));
			vec2 key = cell + seed * 13.7;
			if (room_hash(key + 5.3) > (wear - 0.2) * 0.95) {
				continue;
			}
			vec2 middle = (cell + 0.12 + 0.76 * vec2(room_hash(key), room_hash(key + 31.1))) * DRYWALL_CELL;
			float luck = room_hash(key + 77.7);
			float radius = mix(0.045, 0.46, luck * luck * luck) * mix(0.6, 1.0, wear);
			float turn = (room_hash(key + 44.1) - 0.5) * 1.6;
			vec2 away = uv - middle;
			away = vec2(away.x * cos(turn) - away.y * sin(turn), away.x * sin(turn) + away.y * cos(turn));
			float wide = mix(0.7, 1.45, room_hash(key + 12.9));
			float d = length(away * vec2(1.0 / wide, wide)) - radius + ragged * min(1.0, radius / 0.22);
			if (d < best.x) {
				best = vec3(d, normalize(uv - middle + vec2(1e-5, 0.0)));
			}
		}
	}
	return best;
}

RoomDamage broken_drywall(vec2 uv, float pixel, float wear, float seed, vec3 eye, bool lath) {
	RoomDamage o = RoomDamage(vec3(0.0), vec2(0.0), 0.95, 1.0, 0.0, 0.0);
	vec3 rim = drywall_rim(uv, wear, seed);
	float soft = max(pixel * 0.7, 0.0004);
	// Where the face of the wall came away round the hole.
	float torn = lath ? 0.006 + 0.020 * room_noise(uv * 14.0 + seed)
			: 0.010 + 0.16 * pow(room_fbm(uv * 4.5 + seed + 3.0), 2.0) + 0.022 * room_facets(uv * 13.0);
	torn = max(torn, 0.003);
	o.coverage = smoothstep(torn + soft, torn - soft, rim.x);
	if (o.coverage <= 0.0) {
		return o;
	}

	float speck = room_noise(uv * 420.0);
	vec3 gypsum = vec3(0.66, 0.64, 0.59) * mix(0.82, 1.08, room_fbm(uv * 60.0)) * mix(0.9, 1.05, speck);
	if (rim.x > 0.0) {
		// Next to the hole the board's chalky core, further out the brown layers of its paper.
		float bare = lath ? 1.0 : smoothstep(0.024, 0.016, rim.x + 0.03 * (room_fbm(uv * 32.0) - 0.4));
		vec3 fibres = mix(vec3(0.36, 0.265, 0.17), vec3(0.50, 0.41, 0.30), room_fbm(uv * vec2(55.0, 14.0)))
				* mix(0.85, 1.1, room_noise(uv * vec2(700.0, 90.0)));
		o.albedo = mix(fibres, lath ? gypsum * vec3(0.82, 0.78, 0.71) : gypsum, bare);
		o.height = -mix(0.0003, 0.0012, bare);
		// The torn edge stands up as a lip, and the core crumbles towards the hole.
		float lip = smoothstep(0.004, 0.0, torn - rim.x);
		float crumble = smoothstep(0.012, 0.0, rim.x) * (0.4 + room_noise(uv * 130.0));
		o.normal = rim.yz * (-0.45 * crumble - 0.35 * lip);
		o.normal += (vec2(room_noise(uv * 240.0), room_noise(uv * 240.0 + 51.0)) - 0.5) * 0.35 * bare;
		o.ao = 1.0 - 0.35 * lip;
		return o;
	}

	vec2 lean = eye.xy / max(eye.z, 0.2);
	float skin = lath ? DRYWALL_PLASTER : DRYWALL_BOARD;
	vec2 p = uv - lean * skin;
	float behind = drywall_rim(p, wear, seed).x;
	if (behind > 0.0) {
		// The cut side of the board, seen across the hole.
		float down = clamp(1.0 - behind / max(length(lean) * skin, 1e-4), 0.0, 1.0);
		o.albedo = (lath ? gypsum * vec3(0.72, 0.67, 0.59) : gypsum) * mix(0.75, 1.0, speck);
		o.normal = -rim.yz * 0.75;
		o.height = -skin * down;
		o.ao = mix(0.9, 0.45, down);
		return o;
	}

	float depth = skin;
	if (lath) {
		float row = floor(p.y / DRYWALL_LATH_PITCH);
		float luck = room_hash(vec2(row, floor(p.x / 1.2 + 0.37 * row)) + seed);
		// Snapped laths end at a stub somewhere inside the hole.
		float stub = 0.03 + 0.05 * room_hash(vec2(row, seed + 4.0)) + 0.008 * room_facets(p * 60.0);
		bool whole = luck > 0.5 * wear || behind > -stub;
		float across = abs(fract(p.y / DRYWALL_LATH_PITCH) - 0.5) * DRYWALL_LATH_PITCH;
		float edge = DRYWALL_LATH_WIDTH * 0.5 - across + 0.0012 * (room_noise(vec2(p.x * 30.0, row)) - 0.5);
		float strip = smoothstep(-soft, soft, edge);
		if (whole && strip > 0.5) {
			// Lime left between and over the laths where the plaster came off.
			float lime = smoothstep(0.52, 0.72, room_fbm(p * vec2(9.0, 40.0) + seed) + 0.25 * smoothstep(-0.05, 0.0, behind));
			o.albedo = mix(room_timber(p.yx, row + seed) * 0.85, vec3(0.50, 0.47, 0.41), lime * 0.8);
			o.normal = vec2(0.0, sign(fract(p.y / DRYWALL_LATH_PITCH) - 0.5) * smoothstep(0.004, 0.0, edge) * 0.6);
			o.height = -depth;
			o.ao = mix(0.35, 0.95, smoothstep(0.0, 0.035, -behind));
			return o;
		}
		depth += DRYWALL_LATH;
		p = uv - lean * depth;
	}

	// Into the bay between two studs.
	float bay = (p.x + seed * 0.21) / DRYWALL_STUD_SPACING;
	float stud = floor(bay + 0.5);
	float from_stud = (bay - stud) * DRYWALL_STUD_SPACING;
	float half_stud = DRYWALL_STUD_WIDTH * 0.5;
	vec2 grain = p;
	if (abs(from_stud) < half_stud) {
		o.albedo = room_timber(vec2(from_stud, p.y), stud + seed);
		o.normal = vec2(sign(from_stud) * smoothstep(0.004, 0.0, half_stud - abs(from_stud)) * 0.6, 0.0);
	} else {
		// Clear width left and right of here; the ray meets a stud's side first, or the back of the other board.
		float left = from_stud > 0.0 ? from_stud - half_stud : from_stud + DRYWALL_STUD_SPACING - half_stud;
		float right = DRYWALL_STUD_SPACING - DRYWALL_STUD_WIDTH - left;
		float reach = lean.x > 0.0 ? left / max(lean.x, 1e-4) : right / max(-lean.x, 1e-4);
		if (reach < DRYWALL_CAVITY) {
			depth += reach;
			p = uv - lean * depth;
			o.albedo = room_timber(vec2(reach, p.y), stud + seed + 3.0) * 0.8;
			o.normal = vec2(sign(lean.x) * 0.55, 0.0);
		} else {
			depth += DRYWALL_CAVITY;
			p = uv - lean * depth;
			o.albedo = vec3(0.20, 0.165, 0.125) * mix(0.75, 1.1, room_fbm(p * vec2(6.0, 1.5) + seed));
		}
	}
	o.height = -depth;
	// Dust on everything, and light only as far as the hole lets it in.
	o.albedo = mix(o.albedo, vec3(0.42, 0.39, 0.34), 0.30 * room_fbm(p * vec2(38.0, 9.0) + 9.0));
	float inside = -drywall_rim(p, wear, seed).x;
	float shade = smoothstep(-0.3, 2.6, inside / max(depth, 1e-4));
	o.ao = mix(0.05, 0.80, shade);
	return o;
}

#endif
