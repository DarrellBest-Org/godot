// What every rubble material shares (rubble_kit, rubble_scan): noise, and the dirt, dust and shade a piece takes from
// lying where it lies.

uniform vec3 dust_color : source_color = vec3(0.44, 0.42, 0.39);
uniform float dust : hint_range(0.0, 1.0) = 0.45;
// Dirt per piece: each piece is darkened by up to this much at random, so a heap is not one even brightness. Old
// debris is grimy; clean white plaster in sun burnt out to white.
uniform float grime : hint_range(0.0, 1.0) = 0.35;
// How dark a piece buried among others gets (no sky, little bounce reaches into the heap).
uniform float buried_darkening : hint_range(0.0, 1.0) = 0.65;
// The dirt the debris lies in: it climbs the foot of each piece and films the rest, so pieces belong to the floor
// instead of lying clean on top of it. This is its colour when dry.
uniform vec3 soil_color : source_color = vec3(0.4, 0.345, 0.28);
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

// Instance colours are stored as picked (sRGB) and reach the shader unconverted. Used as they came, 0.7 grey shaded as
// 0.85 and sunlit heaps burnt out.
vec3 to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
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
		albedo *= mix(vec3(1.0), 0.05 + 0.28 * albedo, damp * max(holds, soil));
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
