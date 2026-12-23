shader_type spatial;
// Cut-out fruit clusters (berries, umbels) on grown trees: alpha-scissor, repeat_disable, crown sky occlusion, and
// bidirectional LOD dissolve (near <-> mid <-> far) without green leaf tinting or green backlight.
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, specular_schlick_ggx, alpha_to_coverage;

#include "res://addons/aaa_render/shaders/lod_dissolve.gdshaderinc"

uniform vec4 albedo : source_color = vec4(1.0);
uniform sampler2D albedo_texture : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap_anisotropic, repeat_disable;
uniform float normal_scale : hint_range(-16.0, 16.0) = 1.0;
uniform float roughness : hint_range(0.0, 1.0) = 0.42;
uniform float specular : hint_range(0.0, 1.0) = 0.5;
uniform float alpha_scissor : hint_range(0.05, 0.95) = 0.5;
/// How much of the crown's own shade on the sky's light counts (UV2.x, as in leaf.gdshader).
uniform float crown_shade : hint_range(0.0, 1.0) = 0.0;

varying float v_sky;
varying flat float dissolved;
varying flat float dissolved_in;

void vertex() {
	vec3 viewer = MAIN_CAM_INV_VIEW_MATRIX[3].xyz;
	dissolved = dissolve_share(dissolve, viewer, false);
	dissolved_in = dissolve_in_share(dissolve, dissolve_in, viewer);
	v_sky = 1.0 - clamp(UV2.x, 0.0, 1.0) * crown_shade;
}

void fragment() {
	if (lod_dissolved(dissolved, FRAGCOORD.xy, false) || lod_dissolved(dissolved_in, FRAGCOORD.xy, true)) {
		discard;
	}
	vec4 tex = texture(albedo_texture, UV) * albedo;
	ALBEDO = tex.rgb;
	ALPHA = tex.a;
	ALPHA_SCISSOR_THRESHOLD = alpha_scissor;
	NORMAL_MAP = texture(normal_texture, UV).rgb;
	NORMAL_MAP_DEPTH = FRONT_FACING ? normal_scale : -normal_scale;
	ROUGHNESS = roughness;
	SPECULAR = specular;
	AO = v_sky;
}
