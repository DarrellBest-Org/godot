shader_type spatial;
render_mode blend_mix, depth_draw_never, cull_disabled, skip_vertex_transform, specular_disabled;
// A falling drop as a camera with an open shutter sees it: a streak as long as its fall and as wide as the drop.

uniform float strength = 1.0;
uniform vec3 test_offset;

varying float cover;

const float SMALLEST = 1.0; // pixels: thinner streaks are drawn this wide and that much fainter

void vertex() {
	vec3 streak = MODEL_MATRIX[0].xyz;
	vec3 at = MODEL_MATRIX[3].xyz - test_offset;
	vec3 look = at - INV_VIEW_MATRIX[3].xyz;
	float away = length(look);
	float drop = INSTANCE_CUSTOM.y;
	float pixel = 2.0 * away / (abs(PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE.y);
	float wide = max(drop, pixel * SMALLEST);
	vec3 side = normalize(cross(streak, look) + vec3(1e-6, 0.0, 0.0));
	float open = length(cross(streak, look)) / max(away, 1e-3); // as long as it looks from here
	at += streak * -VERTEX.y + side * VERTEX.x * wide * 2.0 + normalize(streak + vec3(0.0, -1e-6, 0.0)) * -VERTEX.y * drop;
	VERTEX = (VIEW_MATRIX * vec4(at, 1.0)).xyz;
	// A drop covers each spot of its streak for only a part of the time.
	cover = drop / (max(open, drop) + drop) * sqrt(drop / wide) * strength;
	cover = cover / (1.0 + cover) * INSTANCE_CUSTOM.x * smoothstep(0.4, 2.0, away);
	if (cover < 0.0005) {
		VERTEX = vec3(0.0, 0.0, 1.0); // behind the camera
	}
}

float drop_cover(vec2 uv) {
	float across = uv.x * 2.0 - 1.0;
	float along = abs(uv.y * 2.0 - 1.0);
	return cover * exp(-3.0 * across * across) * smoothstep(1.0, 0.5, along);
}

#include "rain_light.gdshaderinc"
