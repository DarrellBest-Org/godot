shader_type spatial;
render_mode blend_add, depth_draw_never, specular_schlick_ggx;
// The line of tears where the lids meet the eye: nothing but its wet highlight, added over what is behind.

uniform float roughness : hint_range(0.0, 0.5) = 0.18;

void fragment() {
	ALBEDO = vec3(0.0);
	ROUGHNESS = roughness;
	SPECULAR = 0.42;
}
