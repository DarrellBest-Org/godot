// Geometry-driven wear (AaaWearVolume, `aaa wear`): a baked 3D texture says, for any point near a surface, how
// many surfaces are close (crevices and edges), how much water runs down there, how much rust bleeds from metal
// above and how much sky it sees. Include this in a spatial shader, call wear_at() with the world position and
// normal, then wear_apply() on the albedo and roughness (or read the fields yourself). With no volume set
// (wear_strength 0) every field is neutral and nothing changes.
//
// Texture layout (wear.py): R surfaces nearby / 4 (flat wall 1, inside corner ~1.7, outside edge < 0.85), G run-off, B rust run-off, A sky exposure.
// Texture X = world X, Y (rows) = world Z, depth (slices) = world Y.

uniform sampler3D wear_volume : hint_default_black, filter_linear, repeat_disable;
uniform vec3 wear_origin = vec3(0.0);
uniform vec3 wear_extent = vec3(1.0);
uniform float wear_voxel = 0.1;
// Distance off the surface the volume is read at: the bake normalizes "surfaces nearby" at this offset (wear.py).
const float WEAR_SAMPLE_OFFSET = 0.15;
uniform float wear_strength = 0.0;
// Per-material dials on top of the volume's strength.
uniform float wear_grime : hint_range(0.0, 1.5) = 1.0;
uniform float wear_runoff : hint_range(0.0, 1.5) = 1.0;
uniform float wear_rust : hint_range(0.0, 1.5) = 1.0;
uniform vec3 wear_grime_color : source_color = vec3(0.30, 0.27, 0.21);
uniform vec3 wear_runoff_color : source_color = vec3(0.36, 0.37, 0.31);
uniform vec3 wear_rust_color : source_color = vec3(0.40, 0.25, 0.13);

struct Wear {
	float crevice; // 0..1: inside corners and cracks, where dirt settles
	float edge;    // 0..1: outside edges and corners, where paint and glaze chip
	float runoff;  // 0..1: water running down from openings and leaks
	float rust;    // 0..1: rust bleeding down from metal above
	float sky;     // 0..1: how much sky (rain, light) reaches here
	float present; // 1 inside a baked volume, 0 elsewhere
};

float wear_hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float wear_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(wear_hash(i), wear_hash(i + vec2(1.0, 0.0)), u.x),
			mix(wear_hash(i + vec2(0.0, 1.0)), wear_hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

Wear wear_at(vec3 world_pos, vec3 world_normal) {
	Wear w;
	vec3 p = world_pos + normalize(world_normal) * WEAR_SAMPLE_OFFSET;
	vec3 uvw = (p - wear_origin) / max(wear_extent, vec3(1e-4));
	float inside = step(0.0, min(min(uvw.x, uvw.y), uvw.z)) * step(max(max(uvw.x, uvw.y), uvw.z), 1.0);
	w.present = inside * step(0.001, wear_strength);
	vec4 s = texture(wear_volume, vec3(uvw.x, uvw.z, uvw.y));
	float nearby = s.r * 4.0;
	float k = w.present * wear_strength;
	w.crevice = smoothstep(1.25, 1.9, nearby) * k * wear_grime;
	w.edge = smoothstep(0.85, 0.6, nearby) * step(0.1, nearby) * k;
	w.runoff = s.g * k * wear_runoff;
	w.rust = s.b * k * wear_rust;
	w.sky = s.a * w.present;
	return w;
}

// Vertical streaks along a wall: thin runs in columns, broken up along their length; amount 0..1 grows them.
// The along-wall coordinate is horizontal and perpendicular to the normal, so streaks line up on any wall.
float wear_streaks(vec3 world_pos, vec3 world_normal, float amount, float seed) {
	vec2 side = normalize(vec2(-world_normal.z, world_normal.x) + vec2(1e-4, 0.0));
	float along = dot(world_pos.xz, side);
	float columns = wear_noise(vec2(along * 38.0 + seed, 0.5)) * 0.6 + wear_noise(vec2(along * 9.0 - seed, 3.1)) * 0.4;
	float broken = wear_noise(vec2(along * 14.0 + seed * 3.0, world_pos.y * 2.3));
	float pattern = columns * 0.7 + broken * 0.3;
	float a = clamp(amount, 0.0, 1.0);
	float threshold = mix(0.98, 0.45, a);
	// Strongest at the source, fading as the run thins out: the field's own decay sets the taper.
	return smoothstep(threshold, threshold + 0.1, pattern) * (0.35 + 0.65 * sqrt(a)) * step(0.002, amount);
}

// Standard treatment: grime in crevices, run-off and rust streaks on walls, rust drips and damp on floors.
// porosity 0 (glaze, paint) .. 1 (bare plaster, concrete) scales how dark water stains get.
void wear_apply(Wear w, vec3 world_pos, vec3 world_normal, float porosity, inout vec3 albedo, inout float roughness) {
	if (w.present < 0.5) {
		return;
	}
	vec3 n = normalize(world_normal);
	float wall = 1.0 - smoothstep(0.5, 0.8, abs(n.y));
	float up = smoothstep(0.7, 0.95, n.y);
	float mottle = wear_noise(world_pos.xz * 3.1 + world_pos.y * 2.3);

	// Grime settles in crevices, thickest at their deepest and on the floor side of a junction.
	float grime = clamp(w.crevice * (0.65 + 0.5 * mottle), 0.0, 1.0);
	albedo = mix(albedo, albedo * wear_grime_color * 2.2, grime * 0.85);
	roughness = mix(roughness, max(roughness, 0.8), grime * 0.7);

	// Water run-off: tannin-dark streaks with a pale mineral fringe at their top, dulling the surface.
	float run = wear_streaks(world_pos, n, w.runoff, 0.0) * wall;
	float stain = run * mix(0.55, 1.0, porosity);
	albedo = mix(albedo, albedo * wear_runoff_color * 2.0, stain * 0.8);
	roughness = mix(roughness, max(roughness, 0.7), run * 0.5);

	// Rust bleeds in narrower, more saturated runs below metal; on floors it lands as drip stains.
	float rust_run = wear_streaks(world_pos, n, w.rust * 0.85, 41.0) * wall;
	float drip = up * smoothstep(0.25, 0.75, w.rust * (0.6 + 0.8 * wear_noise(world_pos.xz * 5.0 + 9.0)));
	float rust = clamp(max(rust_run, drip), 0.0, 1.0);
	// Rust stains the surface it runs over rather than replacing it: tint and darken, strongest near the source.
	albedo = mix(albedo, albedo * wear_rust_color * 2.4 * (0.8 + 0.4 * mottle), rust * 0.6);
	roughness = mix(roughness, 0.9, rust * 0.6);

	// Floors that see the sky stay damp: darker, a little glossier.
	float damp = up * smoothstep(0.15, 0.6, w.sky) * (0.6 + 0.4 * mottle);
	albedo *= mix(1.0, mix(0.85, 0.55, porosity), damp);
	roughness = mix(roughness, roughness * 0.55, damp);
}
