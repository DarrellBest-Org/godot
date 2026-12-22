// The soil of a drift bank (drift_bank.gd): scanned damp soil with grit, dry and lighter on the thick parts, broken up
// into crumbs at the rim. UV.x is the cover (0 at the rim, 1 deep in the bank), UV.y the soil's height in meters.
shader_type spatial;

#include "drift_common.gdshaderinc"

uniform float normal_strength : hint_range(0.0, 3.0) = 1.6;
// Height (m) at which the soil has dried out on top.
uniform float dry_height = 0.09;
uniform float dryness : hint_range(0.0, 1.0) = 0.75;

varying vec3 world_pos;

void vertex() {
	VERTEX.y += DRIFT_LIFT;
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	vec2 p = world_pos.xz;
	float pixel = max(length(dFdx(p)), length(dFdy(p)));
	float edge = drift_edge(p, UV.x, pixel);
	if (edge < 0.0) {
		discard;
	}
	float broad = drift_noise(p * 1.4 + 5.0) * 0.6 + drift_noise(p * 4.3) * 0.4;
	float dry = clamp(smoothstep(0.1, 1.0, UV.y / dry_height + (broad - 0.5) * 1.1) * dryness * (1.0 - 0.8 * wetness), 0.0, 1.0);

	vec3 albedo;
	float rough = 0.93;
	float cavity = 1.0;
	vec3 tilt = vec3(0.0, 0.0, 1.0);
	if (use_scans) {
		vec2 uv = drift_uv(p);
		vec3 grit = drift_scan(grit_albedo, uv).rgb / max(grit_mean, vec3(0.005)) * grit_color;
		vec3 crumb = drift_scan(dry_albedo, uv).rgb / max(dry_mean, vec3(0.005)) * dry_color;
		albedo = mix(grit, crumb, dry);
		vec3 arm = mix(drift_scan(grit_arm, uv).rgb, drift_scan(dry_arm, uv).rgb, dry);
		cavity = arm.r;
		rough = mix(0.75, 1.0, arm.g);
		tilt = mix(drift_scan(grit_normal, uv).xyz, drift_scan(dry_normal, uv).xyz, dry) * 2.0 - 1.0;
	} else {
		albedo = mix(grit_color, dry_color, dry) * (0.7 + 0.6 * drift_noise(p * 60.0));
	}
	// Paler where silt has settled, darker where it stayed wet, a hand's width to a stride across.
	float silt = drift_noise(p * 0.9 + 21.0) * 0.45 + drift_noise(p * 2.7 + 2.0) * 0.35 + drift_noise(p * 8.0) * 0.2;
	albedo *= mix(0.55, 1.65, smoothstep(0.25, 0.75, silt));
	// Damp where it is thin: soil on a wet floor soaks from below.
	float damp = smoothstep(0.35, 0.0, edge) * (1.0 - dry);
	albedo *= mix(1.0, 0.75, damp);
	rough = mix(rough, 0.6, damp * 0.7);
	albedo *= mix(1.0, 0.4, wetness);
	// Water stands in the hollows and levels them; the grit above it only darkens.
	float standing = wetness * smoothstep(0.4, 0.3, silt);
	rough = mix(rough, 0.25, standing);
	tilt.xy *= 1.0 - 0.9 * standing;

	// The scan's normal (OpenGL, V along +Z) on the bank's own slope.
	vec3 up = normalize((INV_VIEW_MATRIX * vec4(NORMAL, 0.0)).xyz);
	vec3 n = normalize(vec3(up.x + tilt.x * normal_strength, up.y * max(tilt.z, 0.1), up.z - tilt.y * normal_strength));
	NORMAL = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
	ALBEDO = albedo * mix(0.55, 1.0, cavity);
	ROUGHNESS = rough;
	SPECULAR = mix(0.25, 0.4, standing);
	AO = cavity;
	AO_LIGHT_AFFECT = 0.4;
}
