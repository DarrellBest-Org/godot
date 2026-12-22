// Glazed ceramic tile: the worn-tile surface (addons/aaa_render/shaders/tile_surface.gdshaderinc: uneven setting, chips,
// cracks, missing tiles over mortar, grime that follows the wear volume), a photographed stain
// layer, and rain water standing on it (addons/aaa_water/shaders/wetness.gdshaderinc).
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/tile_surface.gdshaderinc"
#include "res://addons/aaa_water/shaders/wetness.gdshaderinc"

// A photographed stain layer (a scan's albedo, e.g. a stained plaster wall): its colour relative to
// stain_reference multiplies the tile, so real grime, rust bleed and mould patterns sit on the glaze.
uniform sampler2D stain_map : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_stain_map = false;
uniform float stain_map_size_m = 3.0;
uniform vec3 stain_reference : source_color = vec3(0.86, 0.8, 0.7);
uniform float stain_strength : hint_range(0.0, 1.5) = 0.8;
// Test hook for the reference-comparison checks: adds to the final roughness. Leave at 0.
uniform float roughness_bias = 0.0;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	vec3 wn = normalize(world_normal);
	vec3 to_eye = normalize(CAMERA_POSITION_WORLD - world_pos);
	TileSurface tile = tile_surface(world_pos, wn, to_eye);
	vec3 albedo = tile.albedo;
	float rough = tile.roughness;

	if (use_stain_map) {
		ScanFrame frame = scan_frame(world_pos, wn, stain_map_size_m);
		vec3 stain = scan_texture(stain_map, frame.uv).rgb / stain_reference;
		float dark = clamp(1.0 - dot(stain, vec3(0.333)), 0.0, 1.0);
		albedo *= mix(vec3(1.0), clamp(stain, 0.0, 1.3), stain_strength);
		rough = mix(rough, 0.85, dark * stain_strength);
	}

	Wet wet = wet_at(world_pos, wn, tile.relief);
	wet_apply(wet, world_pos, tile.porosity, albedo, rough);
	rough = clamp(rough + roughness_bias, 0.02, 1.0);
	WetShade shade = wet_shade(wet, world_pos, mat3(VIEW_MATRIX) * tile.normal, VIEW, INV_VIEW_MATRIX, PROJECTION_MATRIX, tile.porosity, rough);

	NORMAL = shade.normal;
	ALBEDO = albedo * shade.diffuse;
	EMISSION = shade.emission;
	ROUGHNESS = rough;
	METALLIC = 0.0;
	SPECULAR = 0.5 * shade.specular;
}
