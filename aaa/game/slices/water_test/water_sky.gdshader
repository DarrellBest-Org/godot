// A plain day sky with broken cloud, so the water has something to reflect. The sun's disc is left out: the water and
// the tiles add its glint themselves.
shader_type sky;

#include "res://materials/shaders/surface_common.gdshaderinc"

uniform vec3 zenith : source_color = vec3(0.14, 0.3, 0.62);
uniform vec3 horizon : source_color = vec3(0.66, 0.76, 0.86);
uniform float cloud_cover : hint_range(0.0, 1.0) = 0.5;
uniform float energy = 1.0;

void sky() {
	float up = max(EYEDIR.y, 0.0);
	vec3 color = mix(horizon, zenith, pow(up, 0.55));
	float toward = max(dot(EYEDIR, LIGHT0_DIRECTION), 0.0);
	color += vec3(0.5, 0.42, 0.3) * pow(toward, 12.0) * 0.6;
	vec2 plane = EYEDIR.xz / (up + 0.12) * 1.1;
	float shape = fbm2(plane + 0.5 * fbm2(plane * 2.0, 3), 6);
	float cloud = smoothstep(0.62 - 0.3 * cloud_cover, 0.86 - 0.3 * cloud_cover, shape) * smoothstep(0.02, 0.2, up);
	float thick = smoothstep(0.45, 0.8, shape);
	vec3 white = mix(vec3(1.15, 1.12, 1.08), vec3(0.5, 0.53, 0.58), thick) + vec3(0.6, 0.5, 0.4) * pow(toward, 6.0);
	color = mix(color, white, cloud * 0.9);
	// A hazy line of trees along the horizon.
	float bearing = atan(EYEDIR.z, EYEDIR.x);
	float crown = 0.07 + 0.1 * fbm2(vec2(bearing * 5.0 + 20.0, 1.0), 3) + 0.03 * fbm2(vec2(bearing * 40.0 + 90.0, EYEDIR.y * 40.0), 3);
	float leaf = fbm2(vec2(bearing, EYEDIR.y) * 60.0 + 40.0, 4);
	vec3 trees = mix(vec3(0.035, 0.055, 0.025), vec3(0.16, 0.2, 0.09), leaf * smoothstep(0.0, crown, EYEDIR.y + 0.03)) + 0.12 * horizon;
	color = mix(trees, color, smoothstep(crown - 0.004, crown + 0.004, EYEDIR.y));
	vec3 ground = mix(vec3(0.1, 0.12, 0.05), 0.35 * horizon, exp(6.0 * min(EYEDIR.y, 0.0)));
	COLOR = mix(ground, color, smoothstep(-0.03, 0.02, EYEDIR.y)) * energy;
}
