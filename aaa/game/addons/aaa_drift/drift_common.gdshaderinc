// Shared by the soil, its film and its debris (addons/aaa_drift): the scans, their colours and where the soil ends.
// Scans are laid in world space on the floor plane; without them (use_scans off) the soil is plain noise.

// The soil and its film are drawn this far (m) above the floor, which they would otherwise fight for the same depth
// where the field is 0.
const float DRIFT_LIFT = 0.002;

uniform bool use_scans = false;
// Damp soil with grit in it, and the dry crumbly soil on top of it.
uniform sampler2D grit_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D grit_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D grit_arm : filter_linear_mipmap_anisotropic, repeat_enable;  // r AO, g roughness
uniform sampler2D grit_height : hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D dry_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D dry_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D dry_arm : filter_linear_mipmap_anisotropic, repeat_enable;
uniform float scan_size_m = 1.3;
// The colour each soil averages to (the scans give the variation round it).
uniform vec3 grit_color : source_color = vec3(0.19, 0.16, 0.128);
uniform vec3 dry_color : source_color = vec3(0.215, 0.18, 0.142);
// The scans' own mean colours, divided out.
uniform vec3 grit_mean : source_color = vec3(0.32, 0.276, 0.21);
uniform vec3 dry_mean : source_color = vec3(0.45, 0.355, 0.24);
// How far noise and grit push the rim about, in units of cover.
uniform float rim_breakup : hint_range(0.0, 2.0) = 1.0;
// 0 as scanned, 1 soaked: darker, no dry crust, with a sheen of water in the hollows.
uniform float wetness : hint_range(0.0, 1.0) = 0.0;
uniform float film_strength : hint_range(0.0, 1.0) = 0.85;

float drift_hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float drift_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(drift_hash(i), drift_hash(i + vec2(1.0, 0.0)), u.x),
			mix(drift_hash(i + vec2(0.0, 1.0)), drift_hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

// Noise around 0 that fades out once its grain is smaller than a pixel (`pixel` in meters), instead of shimmering.
float drift_grain(vec2 p, float per_meter, float pixel) {
	return (drift_noise(p * per_meter) - 0.5) * smoothstep(0.9, 0.3, pixel * per_meter);
}

vec2 drift_uv(vec2 world_xz) {
	return world_xz / scan_size_m;
}

vec2 drift_uv_turned(vec2 uv) {
	return mat2(vec2(0.8253, 0.5646), vec2(-0.5646, 0.8253)) * uv * 0.87 + vec2(0.371, 0.629);
}

// Two samples, the second turned, mixed in patches so the scan does not repeat visibly.
vec4 drift_scan(sampler2D map, vec2 uv) {
	return mix(texture(map, uv), texture(map, drift_uv_turned(uv)), smoothstep(0.35, 0.65, drift_noise(uv * 1.1 + 3.7)));
}

// How far inside the soil a point is once the grit has broken up its rim: above 0 is soil.
float drift_edge(vec2 p, float cover, float pixel) {
	float edge = cover;
	edge += drift_grain(p, 6.0, pixel) * 0.34 * rim_breakup;
	edge += drift_grain(p + 13.0, 19.0, pixel) * 0.34 * rim_breakup;
	edge += drift_grain(p + 29.0, 70.0, pixel) * 0.42 * rim_breakup;
	if (use_scans) {
		edge += (drift_scan(grit_height, drift_uv(p)).r - 0.47) * 1.5 * rim_breakup;
	}
	return edge;
}
