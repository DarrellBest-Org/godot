// Shared helpers for the procedural surface library: hashes, value noise, world-space box projection,
// height-to-normal bump and the wetness model. No textures: every surface is a pure function of world
// position, so modular pieces line up across seams and nothing binary lives in Git.

float hash21(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

vec2 hash22(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.xx + q.yz) * q.zy);
}

float hash31(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.zyx + 31.32);
	return fract((p.x + p.y) * p.z);
}

float value_noise2(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), u.x),
			mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x), u.y);
}

float value_noise3(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	vec3 u = f * f * (3.0 - 2.0 * f);
	float a = mix(mix(hash31(i), hash31(i + vec3(1.0, 0.0, 0.0)), u.x),
			mix(hash31(i + vec3(0.0, 1.0, 0.0)), hash31(i + vec3(1.0, 1.0, 0.0)), u.x), u.y);
	float b = mix(mix(hash31(i + vec3(0.0, 0.0, 1.0)), hash31(i + vec3(1.0, 0.0, 1.0)), u.x),
			mix(hash31(i + vec3(0.0, 1.0, 1.0)), hash31(i + vec3(1.0, 1.0, 1.0)), u.x), u.y);
	return mix(a, b, u.z);
}

float fbm2(vec2 p, int octaves) {
	float sum = 0.0;
	float amp = 0.5;
	for (int i = 0; i < octaves; i++) {
		sum += amp * value_noise2(p);
		p = p * 2.03 + vec2(17.1, 9.7);
		amp *= 0.5;
	}
	return sum;
}

float fbm3(vec3 p, int octaves) {
	float sum = 0.0;
	float amp = 0.5;
	for (int i = 0; i < octaves; i++) {
		sum += amp * value_noise3(p);
		p = p * 2.03 + vec3(17.1, 9.7, 4.3);
		amp *= 0.5;
	}
	return sum;
}

// World position projected onto the plane the surface faces most: meters in, meters out.
vec2 box_project(vec3 world_pos, vec3 world_normal) {
	vec3 a = abs(world_normal);
	if (a.y >= a.x && a.y >= a.z) {
		return world_pos.xz;
	}
	if (a.x >= a.z) {
		return world_pos.zy;
	}
	return world_pos.xy;
}

// Perturbs a view-space normal by the screen-space gradient of a height in meters (Mikkelsen's bump mapping).
vec3 bump_normal(vec3 view_pos, vec3 view_normal, float height) {
	vec3 dpdx = dFdx(view_pos);
	vec3 dpdy = dFdy(view_pos);
	vec3 r1 = cross(dpdy, view_normal);
	vec3 r2 = cross(view_normal, dpdx);
	float det = dot(dpdx, r1);
	vec3 grad = sign(det) * (dFdx(height) * r1 + dFdy(height) * r2);
	return normalize(abs(det) * view_normal - grad);
}

// Where water stands on a floor: a field with its low spots high, and the level above which it is under water for
// `amount` (0..1). Both are shared by every floor surface, so a puddle runs on from one material to the next.
float puddle_field(vec2 floor_pos) {
	return fbm2(floor_pos * 0.42 + vec2(3.1, 8.4), 4) + 0.18 * value_noise2(floor_pos * 2.7);
}

float puddle_level(float amount) {
	return mix(0.78, 0.42, clamp(amount, 0.0, 1.0));
}

// Standing water on an upward-facing surface: x = puddle (0..1), y = damp halo round it (0..1).
vec2 puddles(vec3 world_pos, vec3 world_normal, float amount) {
	float up = smoothstep(0.7, 0.95, world_normal.y);
	float field = puddle_field(world_pos.xz);
	float level = puddle_level(amount);
	float puddle = smoothstep(level, level + 0.035, field) * up * step(0.001, amount);
	float damp = smoothstep(level - 0.14, level + 0.02, field) * up * step(0.001, amount);
	return vec2(puddle, damp);
}

// Water darkens a porous surface and smooths it: albedo and roughness after wetting.
void apply_wetness(vec2 wet, float porosity, inout vec3 albedo, inout float roughness) {
	float soak = max(wet.x, wet.y * 0.7);
	albedo *= mix(1.0, mix(0.85, 0.45, porosity), soak);
	roughness = mix(roughness, 0.18, wet.y * 0.6);
	roughness = mix(roughness, 0.03, wet.x);
}

// --- scanned (photographed) surfaces -------------------------------------------------------------------
// Real PBR scans (Poly Haven, CC0; `aaa assets fetch`) laid in world space on the box-projected plane, so
// modular pieces line up across seams. Two samples, the second rotated and shifted, blend through a
// low-frequency mask so a 2-3 m scan does not visibly repeat across a 24 m hall.

struct ScanFrame {
	vec2 uv;      // texture units (world meters / scan size)
	vec3 tangent; // world direction of +U
	vec3 bitangent; // world direction of +V
};

ScanFrame scan_frame(vec3 world_pos, vec3 world_normal, float scan_size_m) {
	vec3 a = abs(world_normal);
	ScanFrame frame;
	if (a.y >= a.x && a.y >= a.z) {
		frame.uv = world_pos.xz;
		frame.tangent = vec3(1.0, 0.0, 0.0);
		frame.bitangent = vec3(0.0, 0.0, 1.0);
	} else if (a.x >= a.z) {
		frame.uv = vec2(world_pos.z, -world_pos.y);
		frame.tangent = vec3(0.0, 0.0, 1.0);
		frame.bitangent = vec3(0.0, 1.0, 0.0);
	} else {
		frame.uv = vec2(world_pos.x, -world_pos.y);
		frame.tangent = vec3(1.0, 0.0, 0.0);
		frame.bitangent = vec3(0.0, 1.0, 0.0);
	}
	frame.uv /= scan_size_m;
	return frame;
}

// Blend weight between the two samples, and the second sample's UV.
float scan_mix(vec2 uv) {
	return smoothstep(0.38, 0.62, value_noise2(uv * 0.9 + 3.7));
}

vec2 scan_uv2(vec2 uv) {
	const float c = 0.8253356;  // cos 34.4 deg
	const float s = 0.5646425;
	return mat2(vec2(c, s), vec2(-s, c)) * uv + vec2(0.371, 0.629);
}

vec4 scan_texture(sampler2D map, vec2 uv) {
	return mix(texture(map, uv), texture(map, scan_uv2(uv)), scan_mix(uv));
}

// A tangent-space (OpenGL convention) normal map sample turned into a world-space normal.
vec3 scan_world_normal(sampler2D map, ScanFrame frame, vec3 world_normal, float strength) {
	vec3 n = scan_texture(map, frame.uv).xyz * 2.0 - 1.0;
	n.xy *= strength;
	// V grows downward in our UVs (uv.y = -world y on walls), so flip green to keep "up" up.
	n.y = -n.y;
	return normalize(frame.tangent * n.x + frame.bitangent * n.y + world_normal * max(n.z, 0.05));
}
