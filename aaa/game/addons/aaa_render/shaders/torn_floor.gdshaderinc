#ifndef AAA_TORN_FLOOR
#define AAA_TORN_FLOOR
// Sheet vinyl or carpet torn off its floor: holes down to the boards, the torn piece folded back over its own edge
// with its backing up, old glue or underlay left behind. See room_damage.gdshaderinc for the arguments.
//
// Outside the holes coverage is 0 and the caller's own floor shows, but `normal` and `ao` still count there: the sheet
// curls up at a tear and lies in the shadow of a folded piece. So blend albedo, roughness and height by coverage, and
// always add the normal and multiply by the ao.

#include "res://addons/aaa_render/shaders/room_damage.gdshaderinc"

const float TORN_CELL = 1.7;    // at most one tear starts in each square of this size
const float TORN_VINYL = 0.003; // thickness, meters
const float TORN_CARPET = 0.010;
const float TORN_BOARD = 0.089; // width of a floor board

struct TornFloorHit {
	float open;   // meters to the rim of the nearest hole, negative inside
	vec2 away;    // from the hole
	float flap;   // meters inside a folded piece, negative outside it
	vec2 fold;    // direction it was folded towards
	float bend;   // meters from the fold
	vec2 on_flap; // where this point of the piece lay before it was folded
};

float torn_floor_ragged(vec2 uv, float seed, bool carpet) {
	float r = room_facets(uv * 1.7 + seed) * 0.11 + room_facets(uv * 5.1 + seed * 1.3) * 0.035;
	return r + (carpet ? (room_noise(uv * 130.0) - 0.5) * 0.016 : room_facets(uv * 19.0) * 0.006);
}

// Distance from the middle of a tear that is `narrow` times longer along `axis` than its radius, and that much thinner.
float torn_floor_blob(vec2 off, vec2 axis, float narrow) {
	return length(vec2(dot(off, axis) / narrow, dot(off, vec2(-axis.y, axis.x)) * narrow));
}

TornFloorHit torn_floor_hit(vec2 uv, float wear, float seed, bool carpet) {
	TornFloorHit hit = TornFloorHit(10.0, vec2(0.0, 1.0), -10.0, vec2(1.0, 0.0), 10.0, uv);
	vec2 base = floor(uv / TORN_CELL);
	float ragged = torn_floor_ragged(uv, seed, carpet);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 cell = base + vec2(float(x), float(y));
			vec2 key = cell + seed * 11.3;
			if (room_hash(key + 5.3) > (wear - 0.2) * 1.05) {
				continue;
			}
			vec2 middle = (cell + 0.2 + 0.6 * vec2(room_hash(key), room_hash(key + 31.1))) * TORN_CELL;
			float luck = room_hash(key + 77.7);
			float radius = mix(0.34, 0.72, luck * luck) * mix(0.85, 1.0, wear);
			float angle = room_hash(key + 12.9) * TAU;
			vec2 u = vec2(cos(angle), sin(angle));
			vec2 off = uv - middle;
			// Longer than wide, or a small one reads as a puddle.
			float lie = angle + 0.7 + 1.7 * room_hash(key + 9.4);
			vec2 axis = vec2(cos(lie), sin(lie));
			float narrow = mix(1.25, 1.7, room_hash(key + 88.3));
			float blob = torn_floor_blob(off, axis, narrow) - radius + ragged;
			vec2 away = normalize(off + vec2(1e-5, 0.0));
			if (room_hash(key + 61.7) > 0.7) { // torn away and gone
				if (blob < hit.open) {
					hit.open = blob;
					hit.away = away;
				}
				continue;
			}
			// Torn on three sides: open up to the fold, and beyond it the piece itself, turned over.
			float fold = radius * mix(0.15, 0.6, room_hash(key + 23.9));
			float along = dot(off, u);
			float open = max(blob, along - fold);
			if (open < hit.open) {
				hit.open = open;
				hit.away = blob > along - fold ? away : u;
			}
			if (along > fold) {
				vec2 before = uv - u * 2.0 * (along - fold);
				float flap = radius - torn_floor_blob(before - middle, axis, narrow) - torn_floor_ragged(before, seed, carpet);
				// Only part of the piece still hangs on: the rest tore off and is gone.
				vec2 from = before - middle;
				float hangs = radius * mix(0.35, 0.8, room_hash(key + 51.2));
				float side = radius * mix(-0.35, 0.35, room_hash(key + 19.6));
				float torn_off = 0.9 * torn_floor_ragged(before.yx + 3.7, seed, carpet);
				flap = min(flap, hangs - (along - fold) - torn_off);
				flap = min(flap, 0.62 * radius - abs(dot(from, vec2(-u.y, u.x)) - side) - 0.5 * (along - fold) - torn_off);
				if (flap > hit.flap) {
					hit.flap = flap;
					hit.fold = u;
					hit.bend = along - fold;
					hit.on_flap = before;
				}
			}
		}
	}
	return hit;
}

RoomDamage torn_floor(vec2 uv, float pixel, float wear, float seed, vec3 eye, bool carpet) {
	RoomDamage o = RoomDamage(vec3(0.0), vec2(0.0), 0.9, 1.0, 0.0, 0.0);
	float thick = carpet ? TORN_CARPET : TORN_VINYL;
	vec2 lean = eye.xy / max(eye.z, 0.25);
	float soft = max(pixel * 0.7, 0.0004);
	TornFloorHit hit = torn_floor_hit(uv, wear, seed, carpet);

	if (hit.flap > -soft && hit.open > 0.0) {
		// The backing: plain felt under vinyl, a jute weave under carpet.
		o.coverage = smoothstep(-soft, soft, hit.flap);
		vec2 p = hit.on_flap;
		float age = room_fbm(p * 5.0 + seed);
		if (carpet) {
			vec2 weave = abs(fract(p / 0.0045) - 0.5);
			float thread = mix(0.5, smoothstep(0.42, 0.18, max(weave.x, weave.y)), 1.0 - smoothstep(0.0015, 0.004, pixel));
			o.albedo = vec3(0.36, 0.28, 0.175) * mix(0.45, 1.1, thread) * mix(0.7, 1.15, age);
		} else {
			o.albedo = mix(vec3(0.17, 0.14, 0.10), vec3(0.29, 0.25, 0.195), age) * mix(0.9, 1.08, room_noise(p * 600.0));
			// Glue and splinters came up with it.
			o.albedo = mix(o.albedo, vec3(0.16, 0.105, 0.055), 0.55 * smoothstep(0.55, 0.62, room_fbm(p * 9.0 + 4.0)));
		}
		// Years of dirt on it, thickest where it lies lowest.
		float dirt = smoothstep(0.38, 0.75, room_fbm(uv * 4.0 + seed * 3.0) + 0.12 * (room_noise(uv * 90.0) - 0.5));
		o.albedo *= mix(vec3(1.0), vec3(0.42, 0.36, 0.28), dirt);
		// Round over the fold, then nearly flat, its free edge lifting a little.
		float roll = exp(-hit.bend / (carpet ? 0.022 : 0.012));
		float lift = smoothstep(0.05, 0.0, hit.flap);
		o.normal = hit.fold * (-0.80 * roll + 0.22 * lift);
		o.normal += (vec2(room_noise(p * 8.0), room_noise(p * 8.0 + 9.0)) - 0.5) * 0.22;
		o.height = thick * (1.0 + 2.0 * roll + lift);
		o.ao = 1.0 - 0.25 * roll;
		return o;
	}
	if (hit.open > 0.0) {
		// Still the caller's floor: lifting at the tear, dark under the edge of a folded piece.
		float curl = smoothstep(carpet ? 0.05 : 0.07, 0.0, hit.open);
		o.normal = hit.away * 0.30 * curl * curl;
		o.ao = 1.0 - 0.65 * exp(min(hit.flap, 0.0) / (carpet ? 0.022 : 0.012));
		return o;
	}

	o.coverage = 1.0;
	vec2 p = uv - lean * thick;
	float inside = -torn_floor_hit(p, wear, seed, carpet).open;
	if (inside < 0.0) {
		// The torn edge of the sheet, seen across the hole.
		float speck = room_noise(uv * 500.0);
		o.albedo = (carpet ? vec3(0.30, 0.24, 0.16) : vec3(0.34, 0.29, 0.22)) * mix(0.6, 1.1, speck);
		o.normal = -hit.away * 0.6;
		o.height = -thick * 0.5;
		o.ao = 0.7;
		return o;
	}
	// Boards, grey with dirt, dark in the gaps between them.
	float board = floor(p.x / TORN_BOARD);
	float across = (fract(p.x / TORN_BOARD) - 0.5) * TORN_BOARD;
	float end = fract(p.y / 1.9 + room_hash(vec2(board, seed)) * 7.0) * 1.9;
	float gap_at = min(TORN_BOARD * 0.5 - abs(across), min(end, 1.9 - end));
	float gap = smoothstep(0.0015 + soft, 0.0015 - soft, gap_at) * min(1.0, 0.003 / pixel);
	float piece = room_hash(vec2(board, floor(p.y / 1.9 + room_hash(vec2(board, seed)) * 7.0)));
	o.albedo = room_timber(vec2(across + piece, p.y), piece * 9.0 + seed) * mix(0.55, 0.95, piece);
	o.albedo = mix(o.albedo, vec3(0.20, 0.18, 0.15), 0.45 * room_fbm(p * 6.0 + 2.0));
	o.height = -thick;
	float left = room_fbm(p * 3.7 + seed * 5.0) + 0.10 * (room_noise(p * 60.0) - 0.5);
	if (carpet) {
		// Crumbs and patches of foam underlay.
		float foam = smoothstep(0.545, 0.56, left);
		float grit = room_noise(p * 170.0);
		o.albedo = mix(o.albedo, mix(vec3(0.36, 0.22, 0.08), vec3(0.42, 0.34, 0.20), grit) * mix(0.6, 1.1, room_noise(p * 60.0)), foam);
		o.normal += (vec2(grit, room_noise(p * 170.0 + 7.0)) - 0.5) * 0.5 * foam;
		o.height += 0.005 * foam;
		gap *= 1.0 - foam;
	} else {
		// Old mastic, still combed by the trowel, where the felt did not take it along.
		float glue = smoothstep(0.50, 0.53, left);
		vec2 q = p + 0.35 * vec2(room_noise(p * 2.0), room_noise(p * 2.0 + 13.0));
		float comb = sin(q.y * TAU / 0.007) * (1.0 - smoothstep(0.0015, 0.0035, pixel));
		o.albedo = mix(o.albedo, vec3(0.115, 0.068, 0.028) * (1.0 + 0.45 * comb), glue * 0.9);
		o.normal.y += 0.30 * comb * glue;
		o.roughness = mix(o.roughness, 0.55, glue);
		gap *= 1.0 - 0.6 * glue;
	}
	o.normal.x += -sign(across) * smoothstep(0.004, 0.001, gap_at) * 0.35 * (1.0 - gap);
	o.albedo *= 1.0 - 0.85 * gap;
	o.height -= 0.008 * gap;
	o.ao = mix(0.35, 1.0, smoothstep(0.0, thick * 5.0, inside));
	return o;
}

#endif
