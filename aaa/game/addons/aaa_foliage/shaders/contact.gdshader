shader_type spatial;
// The dark a mat of leaves leaves on the face behind it: soft blobs laid on the wall under the stems. Screen-space
// occlusion alone misses it at a distance. COLOR.a is the strength.
render_mode unshaded, blend_mul, depth_draw_never, shadows_disabled, fog_disabled;

uniform float darkness : hint_range(0.0, 1.0) = 0.3;

void fragment() {
	float away = length(UV - 0.5) * 2.0;
	float soft = smoothstep(1.0, 0.1, away);
	ALBEDO = vec3(1.0 - darkness * soft * COLOR.a);
}
