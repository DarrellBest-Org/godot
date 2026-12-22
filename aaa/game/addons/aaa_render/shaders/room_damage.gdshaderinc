#ifndef AAA_ROOM_DAMAGE
#define AAA_ROOM_DAMAGE
// What the damage functions for room surfaces share (broken_drywall.gdshaderinc and its siblings). Plain functions,
// no uniforms: a shader passes a position in meters on its own surface, the size of a pixel there, how worn the place
// is and a seed, and blends the result over its own material by `coverage` or by `height`.
//
// `uv` runs along the surface and up it. `eye` is the direction to the camera on the same axes, with z out of the
// surface; vec3(0, 0, 1) means no parallax.

struct RoomDamage {
	vec3 albedo;    // linear
	vec2 normal;    // x along, y up; z is what is left of the unit length
	float roughness;
	float ao;       // 0..1, light that reaches the bottom of a hole; multiply it into the albedo for direct light too
	float height;   // meters from the sound surface, negative below it
	float coverage; // 0 the shader's own surface .. 1 this one
};

float room_hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float room_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = p - i;
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(room_hash(i), room_hash(i + vec2(1.0, 0.0)), u.x),
			mix(room_hash(i + vec2(0.0, 1.0)), room_hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

float room_fbm(vec2 p) {
	return room_noise(p) * 0.55 + room_noise(p * 2.13 + 7.7) * 0.28 + room_noise(p * 4.37 + 3.1) * 0.17;
}

// Noise made of straight runs and corners, -1..1: how brittle sheets break.
float room_facets(vec2 p) {
	vec2 q = abs(fract(p + 0.31 * abs(fract(p.yx * 0.73) - 0.5)) - 0.5);
	vec2 r = abs(fract(vec2(p.x * 0.8 - p.y * 0.6, p.x * 0.6 + p.y * 0.8) * 1.7 + 0.37) - 0.5);
	return (q.x + q.y) * 1.3 + (r.x + r.y) * 0.7 - 1.0;
}

// Sawn timber, grain along y. x and y in meters.
vec3 room_timber(vec2 p, float seed) {
	float grain = room_noise(vec2(p.x * 260.0 + 3.0 * room_noise(p * vec2(20.0, 2.5) + seed), p.y * 5.0 + seed * 9.1));
	float broad = room_fbm(p * vec2(35.0, 2.0) + seed * 5.7);
	return mix(vec3(0.15, 0.085, 0.042), vec3(0.40, 0.26, 0.14), grain * 0.5 + broad * 0.5);
}

#endif
