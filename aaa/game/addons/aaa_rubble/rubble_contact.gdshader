// The dark where a piece meets the floor: a soft ragged blot multiplied onto whatever lies below. Screen-space
// occlusion is too coarse for hand-sized pieces and small ones cast no shadow, so without it they seem to float.
shader_type spatial;
render_mode unshaded, blend_mul, depth_draw_never, shadows_disabled, fog_disabled;

uniform float strength : hint_range(0.0, 1.0) = 0.75;

void fragment() {
	float r = length(UV * 2.0 - 1.0);
	float dark = strength * COLOR.a * pow(clamp(1.0 - r, 0.0, 1.0), 0.8);
	ALBEDO = vec3(1.0 - dark);
}
