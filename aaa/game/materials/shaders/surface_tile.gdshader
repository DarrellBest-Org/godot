// Glazed ceramic tile laid on a world-space grid: per-tile colour, tilt and gloss, grout, missing tiles,
// grime, a mineral line at the old waterline with algae below it; standing water comes from aaa_water's wetness map.
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/wear.gdshaderinc"
#include "res://addons/aaa_water/shaders/wetness.gdshaderinc"

uniform float tile_size = 0.15;
uniform float grout_width = 0.006;
uniform vec3 tile_color_a : source_color = vec3(0.72, 0.78, 0.76);
uniform vec3 tile_color_b : source_color = vec3(0.60, 0.70, 0.70);
// Upward faces (a basin floor under wall tile of another kind) can use their own tile size and colours.
uniform bool floor_override = false;
uniform float floor_tile_size = 0.25;
uniform vec3 floor_color_a : source_color = vec3(0.82, 0.83, 0.79);
uniform vec3 floor_color_b : source_color = vec3(0.74, 0.76, 0.72);
// Lane lines on the floor faces: dark tile stripes running along X every lane_spacing m (0 = none).
uniform float lane_spacing = 0.0;
uniform float lane_width = 0.25;
uniform vec3 lane_color : source_color = vec3(0.12, 0.14, 0.16);
uniform vec3 grout_color : source_color = vec3(0.34, 0.32, 0.29);
uniform float color_jitter : hint_range(0.0, 1.0) = 0.35;
uniform float glaze_roughness : hint_range(0.02, 1.0) = 0.16;
uniform float missing_chance : hint_range(0.0, 0.5) = 0.03;
uniform float grime : hint_range(0.0, 1.0) = 0.5;
// World height of the old waterline; below it the tile is scaled and stained. Far below the room = none.
uniform float waterline = -100.0;
uniform vec3 algae_color : source_color = vec3(0.18, 0.24, 0.12);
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
	bool floor_face = floor_override && wn.y > 0.7;
	float size = floor_face ? floor_tile_size : tile_size;
	vec2 uv = box_project(world_pos, wn) / size;
	vec2 cell = floor(uv);
	vec2 f = fract(uv);
	float edge = min(min(f.x, 1.0 - f.x), min(f.y, 1.0 - f.y)) * size;
	float aa = max(fwidth(uv.x), fwidth(uv.y)) * size;
	float on_tile = smoothstep(grout_width * 0.5, grout_width * 0.5 + aa + 0.0008, edge);

	// Wear at the tile's centre, so a whole tile falls or stays: tiles let go where water runs and in corners.
	vec2 to_centre = (cell + 0.5 - uv) * size;
	vec3 an = abs(wn);
	vec3 centre = world_pos + ((an.y >= an.x && an.y >= an.z) ? vec3(to_centre.x, 0.0, to_centre.y)
			: (an.x >= an.z ? vec3(0.0, to_centre.y, to_centre.x) : vec3(to_centre.x, to_centre.y, 0.0)));
	Wear tile_wear = wear_at(centre, wn);
	float rnd = hash21(cell);
	vec2 rnd2 = hash22(cell + 7.0);
	// Tiles fall off in patches, not one by one: a low-frequency field raises the odds locally.
	float patch = smoothstep(0.55, 0.8, fbm2(cell * 0.11 + 4.0, 3));
	float damage = 1.0 + 5.0 * tile_wear.runoff + 3.0 * tile_wear.crevice + 2.0 * tile_wear.edge;
	float missing = step(rnd2.x, missing_chance * (0.4 + 6.0 * patch) * damage);
	on_tile *= 1.0 - missing;

	vec3 tile = floor_face ? mix(floor_color_a, floor_color_b, smoothstep(0.3, 0.7, rnd))
			: mix(tile_color_a, tile_color_b, smoothstep(0.3, 0.7, rnd));
	if (floor_face && lane_spacing > 0.0) {
		// Whole tiles only: test the tile's centre, so a stripe follows the grout lines.
		float centre_z = (cell.y + 0.5) * size;
		float from_lane = abs(fract(centre_z / lane_spacing + 0.5) - 0.5) * lane_spacing;
		tile = mix(tile, lane_color, step(from_lane, lane_width * 0.5));
	}
	tile *= 1.0 + (rnd2.y - 0.5) * color_jitter;
	float dirt = fbm3(world_pos * 1.3, 4);
	float fine = fbm3(world_pos * 14.0, 3);
	vec3 grout = grout_color * (0.7 + 0.6 * fine);
	vec3 bed = vec3(0.36, 0.34, 0.31) * (0.6 + 0.8 * fine);
	vec3 albedo = mix(mix(grout, bed, missing), tile, on_tile);

	float rough = mix(0.9, glaze_roughness * (0.75 + 0.6 * rnd2.x), on_tile);
	// Grime: a film that dulls the glaze, thickest where the low-frequency field is high and near the floor.
	float film = grime * smoothstep(0.35, 0.75, dirt + 0.25 * smoothstep(0.6, 0.0, world_pos.y));
	albedo = mix(albedo, albedo * vec3(0.55, 0.52, 0.45), film * 0.8);
	rough = mix(rough, 0.75, film * on_tile);

	// The old waterline: a pale mineral band, with algae staining growing down from it.
	float below = smoothstep(waterline + 0.02, waterline - 0.03, world_pos.y);
	float band = exp(-pow((world_pos.y - waterline + 0.03 * (dirt - 0.5)) / 0.035, 2.0)) * (1.0 - abs(wn.y));
	float algae = below * smoothstep(0.3, 0.7, fbm3(world_pos * vec3(2.0, 0.7, 2.0) + 11.0, 4));
	albedo = mix(albedo, algae_color * (0.6 + 0.8 * fine), algae * 0.7);
	albedo = mix(albedo, vec3(0.78, 0.76, 0.70), band * 0.6);
	rough = mix(rough, 0.85, max(algae * 0.8, band));

	if (use_stain_map) {
		ScanFrame frame = scan_frame(world_pos, wn, stain_map_size_m);
		vec3 stain = scan_texture(stain_map, frame.uv).rgb / stain_reference;
		float dark = clamp(1.0 - dot(stain, vec3(0.333)), 0.0, 1.0);
		albedo *= mix(vec3(1.0), clamp(stain, 0.0, 1.3), stain_strength);
		rough = mix(rough, 0.85, dark * stain_strength);
	}

	Wear wear = wear_at(world_pos, wn);
	wear_apply(wear, world_pos, wn, mix(0.9, 0.15, on_tile), albedo, rough);
	// Glaze crazes and chips on outside edges and corners, showing the pale body under it.
	float chip = wear.edge * smoothstep(0.55, 0.75, fbm3(world_pos * 40.0, 2)) * on_tile;
	albedo = mix(albedo, vec3(0.62, 0.6, 0.55) * (0.8 + 0.4 * fine), chip);
	rough = mix(rough, 0.85, chip);

	// Height: tiles stand 1.5 mm proud of the grout with a soft bevel, each slightly tilted.
	float bevel = smoothstep(grout_width * 0.5, grout_width * 0.5 + 0.004, edge);
	float height = bevel * 0.0015 * (1.0 - missing) + dot(f - 0.5, rnd2 - 0.5) * 0.0006 * on_tile;
	height += (fine - 0.5) * 0.0006 * (1.0 - on_tile);
	NORMAL = bump_normal(VERTEX, NORMAL, height);

	// Water on it fills the grout, the chips and the low tiles first (relief: meters off the glaze).
	float relief = (bevel - 1.0) * 0.002 - missing * 0.009 * (0.6 + 0.8 * fine) - chip * 0.0015
			+ (dot(f - 0.5, rnd2 - 0.5) * 0.0016 + (rnd - 0.5) * 0.0012) * on_tile;
	float porosity = max(1.0 - on_tile, film * 0.6);
	Wet wet = wet_at(world_pos, wn, relief);
	wet_apply(wet, world_pos, porosity, albedo, rough);
	rough = clamp(rough + roughness_bias, 0.02, 1.0);
	WetShade shade = wet_shade(wet, world_pos, NORMAL, VIEW, INV_VIEW_MATRIX, porosity, rough);

	NORMAL = shade.normal;
	ALBEDO = albedo * shade.diffuse;
	EMISSION = shade.emission;
	ROUGHNESS = rough;
	METALLIC = 0.0;
	SPECULAR = 0.5 * shade.specular;
}
