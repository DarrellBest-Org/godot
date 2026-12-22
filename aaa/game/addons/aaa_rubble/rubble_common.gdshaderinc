// What every rubble material shares (rubble_kit, rubble_scan): noise, and the dirt, dust and shade a piece takes from
// lying where it lies. Noise fades to its mean where a pixel covers its cells (surface_filter.gdshaderinc).

#include "res://addons/aaa_render/shaders/surface_filter.gdshaderinc"

uniform vec3 dust_color : source_color = vec3(0.44, 0.42, 0.39);
uniform float dust : hint_range(0.0, 1.0) = 0.45;
// Dirt per piece: each piece is darkened by up to this much at random, so a heap is not one even brightness. Old
// debris is grimy; clean white plaster in sun burnt out to white.
uniform float grime : hint_range(0.0, 1.0) = 0.35;
// How dark a piece buried among others gets (no sky, little bounce reaches into the heap).
uniform float buried_darkening : hint_range(0.0, 1.0) = 0.65;
// The dirt the debris lies in: it climbs the foot of each piece and films the rest, so pieces belong to the floor
// instead of lying clean on top of it. This is its colour when dry.
uniform vec3 soil_color : source_color = vec3(0.57, 0.495, 0.405);
uniform float soiling : hint_range(0.0, 1.0) = 0.85;
// 0 dry, 1 soaked: the debris turns darker and deeper in colour, its dust turns to mud, and water films the tops.
uniform float wetness : hint_range(0.0, 1.0) = 0.0;

float h21(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float h31(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.zyx + 31.32);
	return fract((p.x + p.y) * p.z);
}

float n3(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	vec3 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(mix(h31(i), h31(i + vec3(1, 0, 0)), u.x), mix(h31(i + vec3(0, 1, 0)), h31(i + vec3(1, 1, 0)), u.x), u.y),
			mix(mix(h31(i + vec3(0, 0, 1)), h31(i + vec3(1, 0, 1)), u.x), mix(h31(i + vec3(0, 1, 1)), h31(i + vec3(1, 1, 1)), u.x), u.y), u.z);
}

float fbm(vec3 p) {
	return 0.5 * n3(p) + 0.25 * n3(p * 2.03 + 7.1) + 0.125 * n3(p * 4.07 + 3.3) + 0.0625 * n3(p * 8.1 + 1.7);
}

// n3 and fbm, fading to their mean as a pixel comes to cover their cells (`reach`: cells a pixel).
float n3_filtered(vec3 p, float reach) {
	float keep = band_keep(reach);
	return keep > 0.0 ? mix(0.5, n3(p), keep) : 0.5;
}

float fbm_filtered(vec3 p, float reach) {
	return 0.5 * n3_filtered(p, reach) + 0.25 * n3_filtered(p * 2.03 + 7.1, reach * 2.03)
			+ 0.125 * n3_filtered(p * 4.07 + 3.3, reach * 4.07) + 0.0625 * n3_filtered(p * 8.1 + 1.7, reach * 8.1);
}

// The widest reach of a pixel on the piece, in metres.
float widest_reach(vec3 at) {
	vec3 reach = pixel_reach3(at);
	return max(reach.x, max(reach.y, reach.z));
}

// Instance colours are stored as picked (sRGB) and reach the shader unconverted. Used as they came, 0.7 grey shaded as
// 0.85 and sunlit heaps burnt out.
vec3 to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}

// Tilts a normal by a height field (m) known only per pixel.
vec3 bump(vec3 view_pos, vec3 view_normal, float height) {
	vec3 dpdx = dFdx(view_pos);
	vec3 dpdy = dFdy(view_pos);
	vec3 r1 = cross(dpdy, view_normal);
	vec3 r2 = cross(view_normal, dpdx);
	float det = dot(dpdx, r1);
	vec3 grad = sign(det) * (dFdx(height) * r1 + dFdy(height) * r2);
	return normalize(abs(det) * view_normal - grad);
}

// The nearest stone of a mix with one stone per cell at most: x = how far inside it (above 0 is stone, in cells), y = its
// random. Looks at the eight nearest cells, so stones stay clear of their cell's far side.
vec2 stone_at(vec3 p) {
	vec3 corner = floor(p - 0.5);
	vec2 best = vec2(-1.0, 0.0);
	for (int i = 0; i < 8; i++) {
		vec3 cell = corner + vec3(float(i & 1), float((i >> 1) & 1), float(i >> 2));
		float pick = h31(cell + 0.37);
		vec3 middle = cell + 0.3 + 0.4 * vec3(h31(cell + 11.3), h31(cell + 23.9), h31(cell + 37.1));
		// Crushed stone: a few flat sides, longer one way than the other, no two alike.
		// Each lies its own way: all square to the axes, a flat face cuts them into rows of little bricks.
		vec3 v = p - middle;
		float turn = pick * 71.0;
		float roll = pick * 193.0;
		v.xz = mat2(vec2(cos(turn), sin(turn)), vec2(-sin(turn), cos(turn))) * v.xz;
		v.xy = mat2(vec2(cos(roll), sin(roll)), vec2(-sin(roll), cos(roll))) * v.xy;
		v *= (0.75 + 0.7 * vec3(fract(pick * 5.3), fract(pick * 13.1), fract(pick * 29.9)));
		vec3 sides = abs(vec3(v.x + 0.45 * v.y, v.y - 0.55 * v.z, v.z + 0.4 * v.x));
		float across = mix(length(v), max(max(sides.x, sides.y), sides.z), 0.8);
		float inside = (pick < 0.92 ? 0.12 + 0.42 * fract(pick * 9.7) : -1.0) - across;
		if (inside > best.x) {
			best = vec2(inside, fract(pick * 43.7));
		}
	}
	return best;
}

// Concrete, seen close: a break shows stones of every colour in sandy paste; the cast face is a darker skin with pinholes
// and water stains. `grey` is the piece's own colour, `at` a place in the piece (m), `footprint` a pixel's size there (m):
// stones too small to see are left out. Returns the relief (m).
float concrete(inout vec3 albedo, inout float rough, vec3 grey, vec3 at, float broken, float broad, float fine, float footprint) {
	// Lime and iron tint it warm or cold over a hand's width.
	vec3 paste = grey * mix(vec3(0.8, 0.84, 0.88), vec3(1.16, 1.06, 0.9), smoothstep(0.3, 0.62, broad)) * (0.72 + 0.6 * fine);
	float stain = smoothstep(0.42, 0.6, fbm_filtered(at * vec3(9.0, 3.5, 9.0) + 4.0, footprint * surface_filter * 9.0));
	vec3 skin = grey * (0.5 + 0.35 * broad) * mix(vec3(1.0), vec3(0.5, 0.46, 0.38), stain);
	float relief = (fine - 0.5) * 0.002 * broken;
	float detail = smoothstep(0.006, 0.002, footprint);
	if (detail > 0.0) {
		vec2 stone = stone_at(at * 58.0 + 0.35 * vec3(fine, broad, 1.0 - fine));
		vec2 grit = stone_at(at * 170.0);
		vec3 rock = grey * mix(vec3(0.42, 0.44, 0.5), vec3(1.35, 1.15, 0.88), stone.y * stone.y) * (0.6 + 0.8 * fine);
		float shown = smoothstep(0.0, 0.04, stone.x) * detail;
		// A dark socket where the paste pulled away round it.
		float socket = smoothstep(-0.1, -0.01, stone.x) * (1.0 - shown) * detail;
		paste *= 1.0 - 0.45 * socket;
		paste = mix(paste, paste * mix(0.45, 1.5, grit.y), smoothstep(0.0, 0.1, grit.x) * 0.7 * detail);
		paste = mix(paste, rock, shown);
		relief += broken * detail * (0.008 * clamp(stone.x, 0.0, 0.1) - 0.0005 * socket);
		float pinhole = smoothstep(0.7, 0.76, n3(at * 95.0)) * detail;
		skin *= 1.0 - 0.6 * pinhole;
		relief -= (1.0 - broken) * 0.0014 * pinhole;
	}
	albedo = mix(skin, paste, broken);
	rough = mix(0.82, 0.94, broken);
	return relief;
}

// Dirties a surface in place and returns its occlusion. `holds` is how well it holds dust (glaze sheds it); `water` is
// how much of a film of water lies on it (0 to 1), which levels its relief.
float weather(inout vec3 albedo, inout float rough, vec3 wn, vec3 at, float broad, float fine, float piece,
		float buried, float above, float holds, out float water) {
	// Settled dust on whatever faces up, patchy.
	float settles = smoothstep(0.2, 0.85, wn.y) * dust * (1.0 - 0.9 * wetness) * smoothstep(0.35, 0.65, broad + 0.25 * fine) * holds;
	albedo = mix(albedo, dust_color * (0.9 + 0.2 * fine), settles);
	rough = mix(rough, 0.97, settles);
	albedo *= 1.0 - grime * piece * (0.7 + 0.3 * broad);
	// Soil: caked at the foot, a blotchy film above, some pieces far dirtier than others.
	float dirty = fract(piece * 7.31);
	float foot = smoothstep(0.035, 0.0, above + (fine - 0.45) * 0.05);
	float film = smoothstep(0.62, 0.38, broad + 0.35 * (1.0 - dirty)) * (0.45 + 0.55 * dirty);
	float soil = soiling * max(foot, film * mix(0.6, 1.0, holds));
	albedo = mix(albedo, soil_color * (0.7 + 0.6 * fine), soil);
	rough = mix(rough, 0.95, soil);
	water = 0.0;
	if (wetness > 0.0) {
		// Water in the pores of a rough material darkens it and deepens its colour; glaze takes none in.
		float damp = wetness * mix(0.75, 1.0, smoothstep(0.3, 0.6, n3(at * 2.1 + 3.0)));
		// Soaked concrete, brick and earth send back about half the light they do dry, dark ones less than pale ones.
		albedo *= pow(0.4 + 0.35 * albedo, vec3(damp * max(holds, soil)));
		// A film of water on what faces up, broken where the grain stands out of it: the sheen of wet debris.
		water = damp * smoothstep(0.05, 0.5, wn.y) * smoothstep(0.58, 0.44, broad + 0.25 * fine);
		rough = mix(min(rough, mix(1.0, 0.8, damp)), 0.16, water);
	}
	// Pieces deep in a heap sit in each other's shade; undersides and the crease at the ground are darker still.
	float under = smoothstep(0.02, 0.3, buried) * buried_darkening;
	float below = smoothstep(0.1, -0.7, wn.y) * 0.5;
	float crease = smoothstep(0.02, 0.0, above) * 0.5;
	return (1.0 - under) * (1.0 - below) * (1.0 - crease);
}
