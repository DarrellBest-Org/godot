// Bark and twigs of a plant that has an impostor: what an imported StandardMaterial3D with an albedo texture, a normal
// map and a UV transform draws, plus the dissolve the leaves have (lod_dissolve.gdshaderinc). Without it the wood would
// stand bare to the end of the handover and go in one frame.
#include "res://addons/aaa_render/shaders/lod_dissolve.gdshaderinc"

uniform vec4 albedo : source_color = vec4(1.0);
uniform sampler2D albedo_texture : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap, repeat_enable;
uniform float normal_scale : hint_range(-16.0, 16.0) = 1.0;
uniform float roughness : hint_range(0.0, 1.0) = 0.85;
uniform float specular : hint_range(0.0, 1.0) = 0.5;
uniform vec3 uv1_scale = vec3(1.0);
uniform vec3 uv1_offset = vec3(0.0);
/// How much of the sky the crown hides from the wood counts (UV2.x, as in leaf.gdshader).
uniform float crown_shade : hint_range(0.0, 1.0) = 0.0;

varying float v_sky;
varying flat float dissolved;
varying flat float dissolved_in;

void vertex() {
	vec3 viewer = MAIN_CAM_INV_VIEW_MATRIX[3].xyz;
	dissolved = dissolve_share(dissolve, viewer, false);
	dissolved_in = dissolve_in_share(dissolve, dissolve_in, viewer);
	v_sky = 1.0 - clamp(UV2.x, 0.0, 1.0) * crown_shade;
	UV = UV * uv1_scale.xy + uv1_offset.xy;
}

void fragment() {
	if (lod_dissolved(dissolved, FRAGCOORD.xy, false) || lod_dissolved(dissolved_in, FRAGCOORD.xy, true)) {
		discard;
	}
	vec4 colour = texture(albedo_texture, UV) * albedo;
	ALBEDO = colour.rgb;
	NORMAL_MAP = texture(normal_texture, UV).rgb;
	NORMAL_MAP_DEPTH = normal_scale;
	ROUGHNESS = roughness;
	SPECULAR = specular;
	AO = v_sky;
#ifdef BARK_CUTOUT
	ALPHA = colour.a;
	ALPHA_SCISSOR_THRESHOLD = 0.5;
#endif
#ifdef BARK_ALPHA
	ALPHA = colour.a;
#endif
}
