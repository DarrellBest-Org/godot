// A photographed surface with real relief (cobbles, brick, gravel): a PBR scan with its height map, laid in world space
// at the scan's real size and marched by pom.gdshaderinc. For ground and walls near the player; elsewhere
// surface_scan.gdshader is cheaper. Scans come from aaa_assets.json.
shader_type spatial;

uniform sampler2D albedo_map : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D normal_map : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D arm_map : filter_linear_mipmap_anisotropic, repeat_enable;  // r AO, g roughness, b metal
uniform sampler2D height_map : filter_linear_mipmap, repeat_enable;
uniform float scan_size_m = 2.0;
// The part of the height map that is used, stretched to the full relief: scans rarely fill 0..1.
uniform float height_low : hint_range(0.0, 1.0) = 0.0;
uniform float height_high : hint_range(0.0, 1.0) = 1.0;
uniform vec3 tint : source_color = vec3(1.0);
uniform float brightness : hint_range(0.2, 2.0) = 1.0;
uniform float normal_strength : hint_range(0.0, 3.0) = 1.0;
uniform float roughness_scale : hint_range(0.0, 2.0) = 1.0;
uniform float ao_strength : hint_range(0.0, 1.0) = 1.0;

float scan_height(vec2 uv, float footprint) {
	float lod = log2(max(footprint, 1e-6) * float(textureSize(height_map, 0).x) / scan_size_m);
	return (textureLod(height_map, uv / scan_size_m, lod).r - height_low) / (height_high - height_low);
}

#define POM_HEIGHT(uv, footprint) scan_height(uv, footprint)
#include "res://addons/aaa_render/shaders/pom_surface.gdshaderinc"

void fragment() {
	PomFrame frame = pom_box_frame(pom_world_position, normalize(pom_world_normal),
			normalize(mat3(INV_VIEW_MATRIX) * VIEW));
	if (IN_SHADOW_PASS) {
		DEPTH = pom_depth_value((VIEW_MATRIX * vec4(pom_floor(frame), 1.0)).xyz, PROJECTION_MATRIX);
	} else {
		PomHit hit = pom_surface(frame, length(VERTEX));
		pom_lit_hit = vec4(hit.uv, hit.height, hit.depth_m);
		pom_lit_footprint = hit.footprint;
		vec3 at = (VIEW_MATRIX * vec4(hit.position, 1.0)).xyz;
		DEPTH = pom_depth_value(at, PROJECTION_MATRIX);
		LIGHT_VERTEX = at;

		vec2 uv = hit.uv / scan_size_m;
		vec2 dx = frame.uv_dx / scan_size_m;
		vec2 dy = frame.uv_dy / scan_size_m;
		vec3 arm = textureGrad(arm_map, uv, dx, dy).rgb;
		vec3 normal = pom_map_normal(frame, textureGrad(normal_map, uv, dx, dy).xyz, normal_strength);
		NORMAL = normalize(mat3(VIEW_MATRIX) * normal);
		ALBEDO = textureGrad(albedo_map, uv, dx, dy).rgb * tint * brightness;
		ROUGHNESS = clamp(arm.g * roughness_scale, 0.02, 1.0);
		METALLIC = arm.b;
		AO = mix(1.0, arm.r, ao_strength);
	}
}
