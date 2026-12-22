// Broken and cast concrete for AaaFractureBody, built directly on the rubble kit's concrete and weathering
// functions (rubble_common.gdshaderinc) so fresh wall breaks and rubble beside them read as one material.
// Sampling runs in intact-wall local space (`local_pos + chunk_origin`), so moving chunks never swim and
// neighbouring cut faces match seamlessly.
// Vertex attributes on cut faces: UV2.x = distance to nearest outer wall face (m), UV2.y = normalized signed
// relief displacement (-1 recessed pocket, +1 proud ridge), COLOR.r = per-chunk random in 0..1.
shader_type spatial;
render_mode depth_draw_opaque;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

// Concrete base colour (sRGB), matching RubbleField.concrete_color.
uniform vec3 concrete_color : source_color = vec3(0.6, 0.59, 0.56);
// 1.0 = freshly broken concrete interior (sandy paste, scattered exposed aggregate), 0.0 = poured cast wall skin.
uniform float broken_amount : hint_range(0.0, 1.0) = 1.0;
// Width of the spalled, dusty chipped-edge band where a cut meets the wall's outer skin (m).
uniform float chip_band_m : hint_range(0.0, 0.12) = 0.032;
// Approximate floor height (m) for subtle contact/soil rise on fallen chunks; raised chunks sit above it.
uniform float floor_y = 0.0;

// Intact-wall local position of this chunk's center of mass (m); 0 on the unbroken intact mesh.
instance uniform vec3 chunk_origin = vec3(0.0);

varying vec3 world_pos;
varying vec3 world_normal;
varying vec3 wall_pos;
varying vec2 relief_data;
varying float piece_random;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	wall_pos = VERTEX + chunk_origin;
	relief_data = UV2;
	piece_random = COLOR.r;
}

void fragment() {
	vec3 wn = normalize(world_normal);
	vec3 p = wall_pos;
	float broad = fbm(p * 3.8);
	float mid = fbm(p * 16.0);
	float fine = fbm(p * 52.0);
	float sand = fbm(p * 165.0);
	float grit_grain = n3(p * 340.0);
	float footprint = length(fwidth(wall_pos));

	vec3 albedo;
	float rough;
	float height = 0.0;

	if (broken_amount > 0.5) {
		// Base concrete paste from rubble_common.gdshaderinc (coarse footprint keeps paste colour matching rubble_kit
		// while letting our 3D-lit aggregate and gritty mortar relief take over at 1 m close range without dark rings).
		vec3 kit_albedo;
		float kit_rough;
		concrete(kit_albedo, kit_rough, concrete_color, p, 1.0, broad, fine, max(footprint, 0.008));

		// Dominant sandy Portland-cement mortar paste (~78% coverage) with rich gritty sand & fracture micro-ledges.
		vec3 paste_tint = mix(vec3(0.90, 0.91, 0.93), vec3(1.08, 1.03, 0.96), smoothstep(0.28, 0.72, broad));
		vec3 mortar = concrete_color * paste_tint * (0.74 + 0.36 * fine + 0.22 * (sand - 0.5) + 0.14 * (grit_grain - 0.5));
		albedo = mix(mortar, kit_albedo, 0.50);
		rough = 0.95;

		// Multi-scale fracture micro-ledges and crisp sandy grain bump (catches hard raking sunlight at 1 m).
		float step_relief = (mid - 0.5) * 0.008 + (fine - 0.5) * 0.0036 + (sand - 0.5) * 0.0018 + (grit_grain - 0.5) * 0.0008;
		height = step_relief;

		// Scattered exposed crushed gravel aggregate (~22% area): solid natural stone tones + proud 3D bump shadows.
		float agg_vis = smoothstep(0.018, 0.0025, footprint);
		if (agg_vis > 0.0) {
			vec2 cobble = stone_at(p * 36.0 + 0.22 * vec3(fine, mid, 1.0 - fine));
			float sparse = step(0.55, fract(cobble.y * 13.7));
			float shown = smoothstep(0.01, 0.07, cobble.x) * sparse * agg_vis;
			float bevel = smoothstep(-0.04, 0.02, cobble.x) * (1.0 - shown) * sparse * agg_vis;
			vec3 r_dark = concrete_color * vec3(0.42, 0.44, 0.48);
			vec3 r_tan = concrete_color * vec3(1.08, 0.97, 0.80);
			vec3 r_pale = concrete_color * vec3(1.22, 1.18, 1.10);
			vec3 rock = mix(r_dark, mix(r_tan, r_pale, smoothstep(0.42, 0.9, cobble.y)),
					smoothstep(0.18, 0.72, cobble.y)) * (0.80 + 0.36 * fine);
			// Proud faceted pebble height casts directional sunlight shadows; tiny crevice shade only at base.
			albedo *= 1.0 - 0.14 * bevel;
			albedo = mix(albedo, rock, shown * 0.92);
			rough = mix(rough, mix(0.66, 0.84, cobble.y), shown * 0.6);
			height += (0.013 * clamp(cobble.x, 0.0, 0.16) - 0.0016 * bevel) * sparse * agg_vis;

			// Fine crushed sand & mineral flecks scattered throughout the broken mortar.
			vec2 fine_grit = stone_at(p * 110.0 + 0.2 * vec3(sand, fine, mid));
			float grit_on = smoothstep(0.03, 0.10, fine_grit.x) * step(0.48, fine_grit.y) * agg_vis;
			albedo = mix(albedo, concrete_color * mix(0.54, 1.26, fine_grit.y), grit_on * 0.65);
			height += grit_on * 0.0022;
		}

		// Chipped arris along the jagged rim where the break meets the cast wall: pulverized pale dust & spall pockets.
		float edge_t = 1.0 - smoothstep(0.0, max(chip_band_m, 0.002), relief_data.x);
		float spall = smoothstep(0.32, 0.70, fbm(p * 32.0 + 3.1));
		float chip_pit = edge_t * smoothstep(0.62, 0.82, n3(p * 74.0 + 7.4));
		albedo = mix(albedo, dust_color * 1.18 * (0.88 + 0.24 * fine), edge_t * (0.20 + 0.26 * spall));
		albedo *= 1.0 - 0.24 * chip_pit;
		rough = mix(rough, 0.97, edge_t * 0.6);
		height -= 0.0045 * chip_pit;
	} else {
		// Poured cast concrete wall skin: subtle formwork lifts, gentle mineral variation, fine sandy grain, tiny bug-holes.
		float lift = sin(p.y * 5.2 + broad * 0.9) * 0.028;
		float streaks = smoothstep(0.35, 0.78, fbm(p * vec3(2.8, 0.9, 2.8) + 4.0));
		vec3 base_tone = concrete_color * (0.74 + 0.14 * broad + lift) * mix(vec3(1.0), vec3(0.86, 0.84, 0.80), streaks);
		albedo = base_tone * (0.89 + 0.16 * fine + 0.10 * (sand - 0.5) + 0.05 * (grit_grain - 0.5));
		rough = clamp(0.84 + 0.12 * (fine - 0.5) + 0.04 * streaks, 0.72, 0.96);
		height = (mid - 0.5) * 0.0008 + (fine - 0.5) * 0.0010 + (sand - 0.5) * 0.0006;
		// Occasional realistic 2-4 mm cast-concrete air bug-holes (never polka dots).
		float close_vis = smoothstep(0.005, 0.0015, footprint);
		float bughole = smoothstep(0.86, 0.92, n3(p * 240.0 + 1.7)) * close_vis;
		albedo *= 1.0 - 0.34 * bughole;
		height -= 0.0016 * bughole;
	}

	float above = max(world_pos.y - floor_y, 0.0);
	float water;
	// Disable per-chunk grime variation on intact/cast outer faces so held chunks match the unbroken wall seamlessly.
	float piece_var = broken_amount > 0.5 ? piece_random : 0.0;
	float occlusion = weather(albedo, rough, wn, p, broad, fine, piece_var, 0.0, above, 1.0, water);

	// Recessed hollows in the 3D fracture relief sit in natural crevice AO; proud ridges catch direct sun.
	float cavity_ao = mix(1.0, clamp(0.78 + 0.28 * relief_data.y, 0.55, 1.0), broken_amount);

	NORMAL = bump(VERTEX, NORMAL, height * (1.0 - 0.8 * water));
	ALBEDO = albedo;
	ROUGHNESS = clamp(rough, 0.06, 1.0);
	SPECULAR = mix(0.40 * (1.0 - 0.7 * wetness), 0.5, water);
	METALLIC = 0.0;
	AO = occlusion * cavity_ao;
	AO_LIGHT_AFFECT = 0.65;
}
