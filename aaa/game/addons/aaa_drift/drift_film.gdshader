// Silt and dust thinning out past a drift bank's rim: a see-through film over the floor, drawn from the same mesh as
// the soil, only where the soil itself is not.
shader_type spatial;
render_mode blend_mix, depth_draw_never;

#include "drift_common.gdshaderinc"

varying vec3 world_pos;

void vertex() {
	VERTEX.y += DRIFT_LIFT;
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	vec2 p = world_pos.xz;
	float pixel = max(length(dFdx(p)), length(dFdy(p)));
	float edge = drift_edge(p, UV.x, pixel);
	if (edge >= 0.0) {
		discard;
	}
	float cloud = drift_noise(p * 2.3 + 8.0) * 0.6 + drift_noise(p * 9.0) * 0.4;
	// A stain that fades over a long way, blotchy, then the grains of the last crumbs near the rim.
	float stain = smoothstep(-0.72, 0.1, UV.x + (cloud - 0.5) * 0.75);
	float cover = stain * mix(0.6, 1.0, smoothstep(-0.45, 0.0, edge)) * smoothstep(-0.7, -0.6, UV.x);
	vec3 albedo = grit_color * (0.75 + 0.5 * cloud);
	if (use_scans) {
		albedo *= mix(vec3(1.0), drift_scan(grit_albedo, drift_uv(p)).rgb / max(grit_mean, vec3(0.005)), 0.5);
	}
	ALBEDO = albedo * mix(1.0, 0.4, wetness);
	ROUGHNESS = mix(0.8, 0.6, wetness);
	SPECULAR = 0.25;
	ALPHA = cover * film_strength;
}
