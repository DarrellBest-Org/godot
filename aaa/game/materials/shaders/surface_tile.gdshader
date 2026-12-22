// Glazed ceramic tile laid on a world-space grid and then left for years. Per tile: colour, tilt, a slightly domed
// glaze, chipped edges and corners, cracks. In clusters: missing tiles over ridged mortar. Over everything, at
// 0.3 to 3 m: silt drifted into patches with ragged edges (floors), grime climbing from the ground, run-off and
// waterline scale (walls), and shallow water that tiles, grout and silt stand out of (floors).
// Lines and cracks are box-filtered over the pixel, so a far floor averages to its true tone instead of a dark grid.
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/wear.gdshaderinc"

uniform float tile_size = 0.15;
uniform float grout_width = 0.0035;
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
// Share of tiles lost, roughly; they go in clusters where water runs and in corners. 0 = none.
uniform float missing_chance : hint_range(0.0, 0.5) = 0.03;
// Share of tiles that are cracked, and how far each tile leans out of the plane (radians, typical).
uniform float crack_chance : hint_range(0.0, 1.0) = 0.12;
uniform float tile_tilt : hint_range(0.0, 0.1) = 0.012;
uniform float chipping : hint_range(0.0, 1.0) = 0.5;
uniform float grime : hint_range(0.0, 1.0) = 0.5;
// Floors: how much of the floor lies under silt, and a photographed soil for it (albedo, normal; metres across).
uniform float silt : hint_range(0.0, 1.0) = 0.0;
uniform sampler2D silt_map : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D silt_normal_map : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_silt_map = false;
uniform float silt_map_size_m = 1.3;
uniform vec3 silt_color : source_color = vec3(0.295, 0.262, 0.222);
// Mean linear brightness of silt_map, so silt_color sets the tone and the photograph only the variation.
uniform float silt_map_mean = 0.075;
// Walls: grime climbs this many metres from the ground at world height ground_y (far below the room = none).
uniform float ground_y = -100.0;
uniform float climb_height = 0.6;
// Walls: vertical dirt runs away from any baked source.
uniform float streaks : hint_range(0.0, 1.0) = 0.4;
uniform vec3 film_color : source_color = vec3(0.42, 0.38, 0.31);
uniform vec3 mould_color : source_color = vec3(0.20, 0.19, 0.14);
uniform float wetness : hint_range(0.0, 1.0) = 0.0;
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

// Planar reflection (set each frame by an AaaPlanarReflection node): the mirror camera's image, its
// view-projection, the plane's height and the strength. Only puddles on that plane use it.
uniform sampler2D reflection_texture : hint_default_black, filter_linear, repeat_disable;
uniform mat4 reflection_view_projection;
uniform float reflection_plane_y = -1000.0;
uniform float reflection_strength = 0.0;

varying vec3 world_pos;

// The mirror is HDR: the sun's disc can overflow half floats. Clamp, and drop NaN, before it is lit.
vec3 mirror_sample(vec2 uv) {
	vec3 c = texture(reflection_texture, uv).rgb;
	if (any(isnan(c))) {
		return vec3(0.0);
	}
	return min(c, vec3(32.0));
}
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

// Share of the pixel (width fw, in cells) covered by a line of width w centred on the cell border, e from it.
float line_coverage(float e, float w, float fw) {
	fw = max(fw, 1e-4);
	return clamp(min(e + fw * 0.5, w * 0.5) - max(e - fw * 0.5, -w * 0.5), 0.0, fw) / fw;
}

// fbm with its range stretched to about 0..1 (plain fbm stays near its mean, so thresholds on it do little).
float spread(float n) {
	return clamp((n - 0.47) * 1.9 + 0.5, 0.0, 1.0);
}

// Dirt of a given density (0..1) as it really lies: not an even coat but grains and blotches (noise 0..1) that close
// up as the density rises. Far away the noise is flat and this returns the density itself.
float break_up(float density, float noise, float detail) {
	return mix(density, smoothstep(0.95 - density, 1.6 - density, noise * 1.1 + 0.12), detail);
}

void fragment() {
	vec3 wn = normalize(world_normal);
	float up = smoothstep(0.7, 0.95, wn.y);
	float wall = 1.0 - smoothstep(0.3, 0.7, abs(wn.y));
	bool floor_face = floor_override && wn.y > 0.7;
	float size = floor_face ? floor_tile_size : tile_size;
	vec2 plane = box_project(world_pos, wn);
	vec2 uv = plane / size;
	// Pixel footprint per axis, in cells; px in metres. Detail finer than the pixel fades out.
	vec2 fw = vec2(length(vec2(dFdx(uv.x), dFdy(uv.x))), length(vec2(dFdx(uv.y), dFdy(uv.y))));
	float px = max(fw.x, fw.y) * size;
	float near = 1.0 - smoothstep(0.002, 0.012, px);
	float mid_near = 1.0 - smoothstep(0.02, 0.09, px);
	vec2 cell = floor(uv);
	vec2 c = uv - cell - 0.5;

	float rnd = hash21(cell);
	vec2 rnd2 = hash22(cell + 7.0);
	vec2 rnd3 = hash22(cell + 31.0);
	float fine = mix(0.47, fbm2(plane * 21.0, 3), near);
	float grain = mix(0.5, value_noise2(plane * 190.0), 1.0 - smoothstep(0.001, 0.005, px));

	// Wear at the tile's centre, so a whole tile falls or stays: tiles let go where water runs and in corners.
	vec2 to_centre = -c * size;
	vec3 an = abs(wn);
	vec3 centre = world_pos + ((an.y >= an.x && an.y >= an.z) ? vec3(to_centre.x, 0.0, to_centre.y)
			: (an.x >= an.z ? vec3(0.0, to_centre.y, to_centre.x) : vec3(to_centre.x, to_centre.y, 0.0)));
	Wear tile_wear = wear_at(centre, wn);
	float damage = clamp(0.8 * tile_wear.runoff + 0.5 * tile_wear.crevice + 0.4 * tile_wear.edge, 0.0, 1.0);

	// Edges: every tile is laid a little off, its glaze edge eaten by chips; corners break off as wedges.
	float gap = grout_width * (0.7 + 0.8 * rnd3.x);
	float bite = mix(0.35, value_noise2(plane * 55.0) * 0.65 + value_noise2(plane * 140.0) * 0.35, near);
	float worn_tile = chipping * (0.35 + 0.65 * damage) * smoothstep(0.35, 1.0, rnd3.y + 0.4 * damage);
	float chip_depth = worn_tile * 0.02 * smoothstep(0.42, 0.95, bite);
	vec2 to_border = (0.5 - abs(c));
	float lines = 1.0 - (1.0 - line_coverage(to_border.x, gap / size, fw.x)) * (1.0 - line_coverage(to_border.y, gap / size, fw.y));
	float border = min(to_border.x, to_border.y) * size;
	float corner_rnd = hash21(cell * 2.0 + step(vec2(0.0), c) + 91.0);
	float corner_cut = size * 0.42 * chipping * smoothstep(0.86 - 0.3 * damage, 1.0, corner_rnd);
	float to_corner = (to_border.x + to_border.y) * size + (bite - 0.5) * 0.018;
	float soft = max(px, 0.0006);
	float chipped = max(1.0 - smoothstep(chip_depth, chip_depth + soft, border), 1.0 - smoothstep(corner_cut, corner_cut + soft, to_corner));
	chipped *= step(0.001, chip_depth + corner_cut) * mid_near;

	// Cracked tiles: one break across the tile, sometimes a second off it; the pieces lean apart.
	float crack_angle = rnd2.y * TAU;
	vec2 crack_n = vec2(cos(crack_angle), sin(crack_angle));
	float jag = (value_noise2(plane * 34.0) - 0.5) * 0.02 + (value_noise2(plane * 120.0) - 0.5) * 0.004;
	float crack_d = dot(c - (rnd3 - 0.5) * 0.5, crack_n) * size + jag;
	float crack2_d = dot(c - (rnd3 - 0.5) * 0.5, vec2(-crack_n.y, crack_n.x) + crack_n * 0.5) * size + jag;
	float is_cracked = step(hash21(cell + 53.0), crack_chance * (0.6 + 2.5 * damage));
	float has_second = step(0.5, rnd3.x) * step(0.0, crack_d);
	float crack_w = 0.0022;
	float crack_px = max(crack_w, px * 0.7);
	float crack = (1.0 - smoothstep(crack_px * 0.5, crack_px * 1.2, min(abs(crack_d), mix(1.0, abs(crack2_d), has_second))));
	crack *= is_cracked;
	float piece = is_cracked * (step(0.0, crack_d) + has_second * step(0.0, crack2_d));
	// Settlement cracks: they wander across many tiles, and end.
	vec2 bent = plane + (vec2(fbm2(plane * 1.7, 4), fbm2(plane * 1.7 + 40.0, 4)) - 0.47) * 0.45;
	float long_field = value_noise2(bent * 0.55 + 12.0);
	float long_px = abs(long_field - 0.5) / max(length(vec2(dFdx(long_field), dFdy(long_field))), 1e-5);
	float long_mask = smoothstep(0.52, 0.6, value_noise2(plane * 0.35 + 70.0)) * step(0.001, crack_chance);
	float long_crack = (1.0 - smoothstep(0.35, 1.3, long_px * min(px / 0.0018, 1.0))) * long_mask;
	crack = max(crack, long_crack) * min(crack_w * 1.6 / max(px, 1e-5), 1.0);

	// Tiles fall off in patches, not one by one; about a third leave a shard behind.
	float loose = spread(fbm2(cell * 0.19 + 4.0, 3)) + 0.45 * (rnd2.x - 0.5) + 0.4 * damage;
	float missing = step(1.0 - 3.2 * missing_chance, loose);
	missing = max(missing, step(hash21(cell + 77.0), missing_chance * 0.12)) * step(0.0001, missing_chance);
	float shard = step(0.68, rnd) * smoothstep(-soft, soft, crack_d - size * 0.1);
	missing *= 1.0 - shard;
	float on_tile = (1.0 - lines) * (1.0 - missing) * (1.0 - chipped);

	// --- the clean materials: glaze, grout, chipped body, mortar bed
	vec3 tile = floor_face ? mix(floor_color_a, floor_color_b, smoothstep(0.2, 0.8, rnd))
			: mix(tile_color_a, tile_color_b, smoothstep(0.2, 0.8, rnd));
	if (floor_face && lane_spacing > 0.0) {
		// Whole tiles only: test the tile's centre, so a stripe follows the grout lines.
		float centre_z = (cell.y + 0.5) * size;
		float from_lane = abs(fract(centre_z / lane_spacing + 0.5) - 0.5) * lane_spacing;
		tile = mix(tile, lane_color, step(from_lane, lane_width * 0.5));
	}
	float batch = value_noise2(cell * 0.13 + 21.0);
	tile *= 1.0 + (rnd2.y - 0.5) * color_jitter + (batch - 0.5) * 0.25;
	// Some tiles yellowed or were replaced from another batch.
	float odd = smoothstep(0.86, 0.9, rnd3.x);
	tile = mix(tile, tile * mix(vec3(1.12, 0.98, 0.72), vec3(0.72, 0.75, 0.78), step(0.5, rnd3.y)), odd * 0.8);
	tile *= 1.0 - 0.06 * piece;
	tile *= 0.94 + 0.12 * fine;

	float broad = spread(fbm2(plane * 0.7 + 5.0, 4));
	vec3 grout = grout_color * mix(0.95, 0.35, broad) * (0.6 + 0.4 * fine);
	vec3 body = vec3(0.60, 0.52, 0.43) * (0.7 + 0.5 * fine);
	vec3 bed = vec3(0.60, 0.58, 0.54) * (0.6 + 0.8 * fine);
	ScanFrame stain_frame = scan_frame(world_pos, wn, stain_map_size_m);
	vec3 stain = vec3(1.0);
	if (use_stain_map) {
		stain = scan_texture(stain_map, stain_frame.uv).rgb / stain_reference;
		bed *= 0.5 + 0.9 * scan_texture(stain_map, stain_frame.uv * 3.7).rgb;
	}
	// The mortar keeps the comb of the trowel, and the ghost of the grout lines.
	vec2 comb_dir = vec2(cos(floor(hash21(floor(cell / 5.0)) * 4.0) * 0.7), sin(floor(hash21(floor(cell / 5.0)) * 4.0) * 0.7));
	float comb = 0.5 + 0.5 * sin(dot(plane, comb_dir) * TAU / 0.009 + fine * 9.0);
	comb = mix(0.5, comb * smoothstep(0.45, 0.75, value_noise2(plane * 11.0 + 3.0)), 1.0 - smoothstep(0.0012, 0.003, px));
	bed *= 0.86 + 0.28 * comb;
	bed *= mix(0.55, 1.0, smoothstep(0.0, 0.012, border));
	vec3 under = mix(grout, body, chipped * (1.0 - lines) * step(0.45, rnd3.x + 0.25 * wall));
	under = mix(under, bed, missing);
	vec3 albedo = mix(under, tile, on_tile);
	float rough = mix(0.92, glaze_roughness * (0.7 + 0.9 * rnd2.x), on_tile);

	// --- dirt, in the order it came
	if (use_stain_map) {
		float dark = clamp(1.0 - dot(stain, vec3(0.333)), 0.0, 1.0);
		albedo *= mix(vec3(1.0), clamp(stain, 0.0, 1.3), stain_strength);
		rough = mix(rough, 0.75, dark * stain_strength);
	}
	// A film dulls the glaze everywhere a little, and in wide clouds a lot; it rubs off tile centres last.
	float rim = 1.0 - smoothstep(0.0, 0.03, border);
	float film = grime * clamp(0.25 + 0.95 * smoothstep(0.3, 0.8, broad + 0.25 * (fine - 0.5)) + 0.35 * rim * mid_near, 0.0, 1.0);
	albedo = mix(albedo, albedo * mix(vec3(0.74, 0.68, 0.58), vec3(0.60, 0.53, 0.41), wall), film * 0.8);
	// Part of the film is opaque dust and lime: it greys strong tile colours instead of only darkening them.
	albedo = mix(albedo, film_color * (0.7 + 0.6 * fine), film * film * 0.45 * smoothstep(0.35, 0.7, fine + 0.35 * broad));
	rough = mix(rough, 0.6, film * on_tile * (0.55 + 0.6 * fine));

	if (wall > 0.0) {
		// Runs of dirt: some long, some short, each starting where a grout line or a crack lets water out.
		float along = plane.x;
		float bay = spread(value_noise2(vec2(along * 0.9, 4.0)) * 0.6 + value_noise2(vec2(along * 0.31, 9.0)) * 0.34);
		float run = max(wear_streaks(world_pos, wn, streaks * bay * 1.3, 13.0), 0.8 * wear_streaks(world_pos * vec3(0.3, 0.4, 0.3), wn, streaks * bay, 5.0)) * wall;
		albedo = mix(albedo, albedo * vec3(0.30, 0.26, 0.19), run * 0.85);
		rough = mix(rough, 0.8, run * 0.7);

		// Mould and old dirt in blots of a hand to a metre across, growing out of the grout and the damp places.
		vec2 sway = plane + (vec2(fbm2(plane * 2.3 + 60.0, 3), fbm2(plane * 2.3 + 80.0, 3)) - 0.44) * 0.5;
		float blot = spread(fbm2(sway * vec2(1.9, 1.0) + 17.0, 5)) + 0.5 * (spread(fbm2(plane * 8.0, 5)) - 0.5)
				+ 0.12 * lines + 0.35 * tile_wear.runoff + 0.25 * tile_wear.crevice - 0.08 * rnd3.y;
		// Colonies and grains, drawn out downwards a little where water carried them.
		float speckle = 0.55 * spread(fbm2(plane * vec2(31.0, 19.0) + 7.0, 4)) + 0.45 * spread(fbm2(plane * vec2(74.0, 40.0) + 3.0, 3));
		float speckled = 1.0 - smoothstep(0.012, 0.04, px);
		float mould = break_up(0.95 * smoothstep(0.90 - 0.4 * grime, 1.5 - 0.4 * grime, blot), speckle, speckled);
		float stained = smoothstep(0.75 - 0.4 * grime, 1.15 - 0.4 * grime, blot);
		albedo = mix(albedo, albedo * vec3(0.55, 0.47, 0.32), stained * 0.55 * wall);
		albedo = mix(albedo, mould_color * (0.5 + 1.0 * fine), mould * 0.8 * wall);
		rough = mix(rough, 0.85, mould * wall);

		// Grime climbs from the ground: solid at the foot, breaking into fingers and blots higher up.
		float height_up = world_pos.y - ground_y;
		float reach = climb_height * (0.35 + 1.3 * spread(fbm2(vec2(along * 1.1, 2.0), 3)));
		float climb = 1.0 - height_up / max(reach, 0.01);
		climb += (spread(fbm2(plane * vec2(3.6, 2.4) + 3.0, 5)) - 0.5) * 1.5 + (fine - 0.47) * 0.6 + 0.15 * lines - 0.12 * rnd;
		float foot = break_up(smoothstep(-0.15, 0.85, climb), speckle, speckled) * step(0.0, height_up + 0.2) * wall;
		vec3 foot_color = mix(silt_color * 0.8, algae_color * 0.8, 0.6 * broad) * (0.6 + 0.8 * fine);
		albedo = mix(albedo, foot_color, foot * 0.88);
		rough = mix(rough, 0.88, foot);

		// The old waterline: scale in bands as the level fell, and algae below, darker with depth.
		float wobble = 0.05 * (value_noise2(vec2(along * 1.3, 1.0)) - 0.5) + 0.02 * (value_noise2(plane * 16.0) - 0.5);
		float under_line = waterline + wobble - world_pos.y;
		float bands = (under_line > 0.0 ? exp(-under_line / 0.05) : exp(-pow(under_line / 0.008, 2.0)))
				+ 0.6 * exp(-pow((under_line - 0.19) / 0.035, 2.0));
		bands *= smoothstep(0.42, 0.72, spread(fbm2(plane * vec2(2.3, 11.0), 3)) + 0.4 * (fine - 0.47)) * wall;
		// Scum gathered just above the line as the water stood there.
		float scum = exp(-pow((under_line + 0.05) / 0.045, 2.0)) * wall * (0.4 + 0.9 * fine);
		albedo = mix(albedo, albedo * vec3(0.40, 0.33, 0.21), clamp(scum, 0.0, 1.0) * 0.8);
		float algae = smoothstep(0.0, 0.05, under_line) * wall * (1.0 - smoothstep(20.0, 30.0, under_line));
		algae *= clamp(0.25 + 0.75 * smoothstep(0.3, 0.75, spread(fbm2(plane * vec2(2.2, 0.9) + 11.0, 4)) + 0.25 * under_line), 0.0, 1.0);
		albedo = mix(albedo, mix(albedo * vec3(0.60, 0.68, 0.36), algae_color * 1.4, 0.35) * (0.7 + 0.6 * fine), algae * 0.7);
		albedo = mix(albedo, vec3(0.52, 0.48, 0.38) * (0.6 + 0.7 * fine), clamp(bands, 0.0, 1.0) * 0.55);
		rough = mix(rough, 0.85, max(algae * 0.6, clamp(bands, 0.0, 1.0)));
	}

	Wear wear = wear_at(world_pos, wn);
	wear_apply(wear, world_pos, wn, mix(0.9, 0.15, on_tile), albedo, rough);
	albedo = mix(albedo, albedo * 0.12, crack * 0.9);
	rough = mix(rough, 0.9, crack);

	// --- floors: silt first, then water. Water stands where the field is high; silt settles round the same low spots.
	float amount = clamp(wetness + 0.7 * wear.sky, 0.0, 1.0);
	float has_water = up * step(0.001, amount);
	float over = puddle_field(world_pos.xz) - puddle_level(amount);
	float damp = smoothstep(-0.16, 0.02, over) * has_water;
	float cover = 0.0;
	float relief = 0.0;
	vec3 soil_normal = wn;
	if (silt > 0.0 && up > 0.0) {
		vec2 q = plane + (vec2(fbm2(plane * 1.4, 3), fbm2(plane * 1.4 + 23.0, 3)) - 0.44) * 0.8;
		float drift = spread(fbm2(q * 0.62 + 31.0, 3));
		float ragged = spread(fbm2(q * 3.1 + 8.0, 4));
		float crumbs = mix(0.5, spread(fbm2(plane * 26.0, 3)), 1.0 - smoothstep(0.008, 0.03, px));
		float load = (drift - 0.5) * 0.9 + (ragged - 0.5) * 1.0 + (crumbs - 0.5) * 0.4;
		load += 1.0 * wear.crevice + 0.25 * damp + (silt - 0.85);
		load += 0.10 * lines - 0.08 * missing - 0.10 * rnd2.x;
		cover = smoothstep(0.0, 0.07, load) * up;
		float thin = smoothstep(-0.55, 0.05, load) * up;
		// Crumbs lie scattered beyond the edge of each patch.
		float specks = smoothstep(0.80 - 0.22 * thin, 0.84 - 0.22 * thin, value_noise2(plane * 61.0) * 0.35 + value_noise2(plane * 23.0 + 5.0) * 0.4 + value_noise2(plane * 150.0) * 0.25);
		cover = max(cover, mix(0.25 * thin * thin, specks, near) * up * 0.9);
		relief = smoothstep(0.0, 0.5, load);
		vec3 soil = silt_color * (0.6 + 0.8 * crumbs);
		if (use_silt_map) {
			ScanFrame soil_frame = scan_frame(world_pos, wn, silt_map_size_m);
			vec3 photo = scan_texture(silt_map, soil_frame.uv).rgb;
			soil = photo / silt_map_mean * silt_color;
			// Z is rebuilt: a map imported as a normal map keeps only red and green (scan_world_normal reads blue).
			vec2 slope = scan_texture(silt_normal_map, soil_frame.uv).xy * 2.0 - 1.0;
			float rise = sqrt(max(1.0 - dot(slope, slope), 0.05));
			soil_normal = normalize(soil_frame.tangent * slope.x - soil_frame.bitangent * slope.y + wn * rise);
		}
		// Thin silt is a smear the tile shows through; thick silt hides it.
		albedo = mix(albedo, mix(albedo * 0.45, silt_color, 0.45), thin * 0.45);
		rough = mix(rough, 0.55, thin * 0.6);
		albedo = mix(albedo, soil, cover * 0.96);
		rough = mix(rough, 0.95, cover);
	}

	// Heights in metres: the tile's face 0, grout, chips and mortar below, silt above.
	float tile_lean = dot(c, rnd2 - 0.5) * size * tile_tilt * 2.0;
	float surface = mix(-0.0018, tile_lean * (1.0 - missing), on_tile) - 0.004 * missing + 0.0012 * comb * missing;
	surface = mix(surface, 0.0005 + 0.007 * relief + 0.003 * (fine - 0.5), cover);
	surface += 0.0006 * (grain - 0.5) * (1.0 - on_tile * (1.0 - cover));
	// Water is level: whatever stands higher breaks its surface, so shores follow grout, chips and silt.
	float depth = over * 0.045 - surface;
	float water = smoothstep(0.0, 0.0012 + px * 0.05, depth) * has_water;
	damp = max(damp, water);
	apply_wetness(vec2(water, damp), max(cover * 0.8, mix(0.9, 0.0, on_tile)), albedo, rough);
	albedo *= mix(vec3(1.0), vec3(0.62, 0.58, 0.50), water * smoothstep(0.0, 0.012, depth));
	// Wet glaze beside the puddles is a thin mirror of its own, leaning with each tile; wet silt only glistens.
	rough = mix(rough, 0.09 + 0.1 * fine, damp * (1.0 - water) * on_tile * (1.0 - cover) * 0.8);
	rough = mix(rough, max(rough, 0.42), cover * (1.0 - water));

	// Normals: each tile leans and its glaze is slightly domed; the fine relief fades with distance.
	vec2 lean = (rnd2 - 0.5) * 2.0;
	lean *= tile_tilt * (0.5 + 2.0 * pow(rnd3.y, 6.0));
	lean += (hash22(cell + piece * 17.0 + 3.0) - 0.5) * 0.05 * step(0.5, piece);
	lean += c * 0.02 + (vec2(value_noise2(plane * 13.0), value_noise2(plane * 13.0 + 50.0)) - 0.5) * 0.02;
	lean *= on_tile * (1.0 - cover);
	vec3 leaned = normalize(mix(wn, soil_normal, cover * mid_near) + stain_frame.tangent * lean.x + stain_frame.bitangent * lean.y);
	leaned = normalize(mix(leaned, wn, water));
	vec3 view_normal = normalize((VIEW_MATRIX * vec4(leaned, 0.0)).xyz);
	NORMAL = bump_normal(VERTEX, view_normal, surface * near * (1.0 - water));

	// Standing water on the mirror's plane reflects the scene through the planar mirror (Schlick, water F0
	// 0.02), and its own specular is turned down there so the sky probe does not add a second reflection.
	float mirrored = 0.0;
	if (reflection_strength > 0.0 && water > 0.0 && abs(world_pos.y - reflection_plane_y) < 0.05) {
		vec4 clip = reflection_view_projection * vec4(world_pos, 1.0);
		if (clip.w > 0.0) {
			vec2 ripple = vec2(value_noise2(world_pos.xz * 9.0), value_noise2(world_pos.xz * 9.0 + 17.0)) - 0.5;
			vec2 mirror_uv = clip.xy / clip.w * vec2(0.5, -0.5) + 0.5 + ripple * 0.004;
			float facing = clamp(dot(normalize(NORMAL), normalize(VIEW)), 0.0, 1.0);
			float fresnel = 0.02 + 0.98 * pow(1.0 - facing, 5.0);
			mirrored = water;
			EMISSION = mirror_sample(mirror_uv) * fresnel * mirrored * reflection_strength;
			albedo *= mix(1.0, 0.5, mirrored);
		}
	}

	ALBEDO = albedo;
	ROUGHNESS = clamp(rough + roughness_bias, 0.02, 1.0);
	METALLIC = 0.0;
	SPECULAR = mix(mix(0.5, 0.25, cover), 0.0, mirrored);
}
