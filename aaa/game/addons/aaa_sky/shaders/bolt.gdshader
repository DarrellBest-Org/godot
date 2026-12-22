shader_type spatial;
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, skip_vertex_transform, fog_disabled;
// A lightning bolt: a ribbon along the channel that turns to the camera, a thin core in a faint glow. The channel is
// finger-thick; what one sees is its glare, which is as wide at any distance.

uniform vec3 light = vec3(1.0);
uniform float branches = 1.0; // only the first stroke lights them

varying flat float shown;
varying float core;

void vertex() {
	vec3 at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	vec3 along = normalize(mat3(MODEL_MATRIX) * NORMAL);
	vec3 look = at - INV_VIEW_MATRIX[3].xyz;
	float pixel = 2.0 * length(look) / (abs(PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE.y);
	float fine = max(1.2 * COLOR.r, pixel * mix(0.4, 0.85, COLOR.r));
	float wide = max(6.0 * COLOR.r, 2.0 * pixel);
	at += normalize(cross(along, look)) * (UV.x * 2.0 - 1.0) * wide;
	core = wide / fine;
	shown = COLOR.g * mix(branches, 1.0, step(0.99, COLOR.r));
	VERTEX = (VIEW_MATRIX * vec4(at, 1.0)).xyz;
	POSITION = PROJECTION_MATRIX * vec4(VERTEX, 1.0);
	// A game's camera may see less far than lightning is: then it stands behind everything.
	POSITION.z = max(POSITION.z, 1e-7 * POSITION.w);
}

void fragment() {
	float off = abs(UV.x * 2.0 - 1.0);
	float glare = 0.02 * pow(1.0 - off, 2.0);
	ALBEDO = light * shown * (exp(-off * off * core * core) + glare);
}
