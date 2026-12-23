shader_type spatial;
// Leaves for any plant: scanned albedo with alpha, a normal map, light glowing through the blade from behind,
// drying per leaf, wind. Works on a MultiMesh of single leaves (an atlas cell per instance) and on a plain
// plant mesh (atlas_grid 1 x 1, no instance data).
//
// MultiMesh instance data:
//   COLOR.rgb        tint, COLOR.a how open the leaf is to the light (0 buried in the canopy .. 1 outside)
//   INSTANCE_CUSTOM  x atlas cell, y wind phase 0..1, z dryness 0..1, w wind strength 0..1
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, specular_schlick_ggx, alpha_to_coverage;

#include "res://addons/aaa_render/shaders/lod_dissolve.gdshaderinc"

uniform sampler2D albedo_texture : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap_anisotropic, repeat_disable;
uniform ivec2 atlas_grid = ivec2(1, 1);
uniform bool instanced = true;
uniform vec4 tint : source_color = vec4(1.0);
uniform float saturation : hint_range(0.0, 2.0) = 1.0;
uniform float normal_strength : hint_range(0.0, 2.0) = 1.0;
/// Light through the blade: colour of what a thin green leaf lets through, times its own albedo.
uniform vec3 transmission_tint : source_color = vec3(0.86, 0.95, 0.30);
uniform float transmission : hint_range(0.0, 4.0) = 1.4;
/// Of the upper face; the underside is always duller. A waxy leaf (oak, toyon) is near 0.4, a soft one (elder) 0.55.
uniform float roughness : hint_range(0.0, 1.0) = 0.62;
/// 0.5 is a leaf's own wax (index of refraction 1.5).
uniform float specular : hint_range(0.0, 1.0) = 0.25;
/// For cards of many leaves: how far apart the leaves of a card face (mean square slope). Past the distance where they
/// blur into one normal, their glints spread by as much, or the whole card would flash like one leaf.
uniform float facing_spread : hint_range(0.0, 1.0) = 0.0;
/// How much of the crown's own shade on the sky's light counts, for a plant mesh whose UV2.x says how much of the sky the
/// rest of the plant hides from that point (`aaa grow-tree` writes it). Leave at 0 for a mesh with another UV2.
uniform float crown_shade : hint_range(0.0, 1.0) = 0.0;
/// For shading normals bent towards a crown's round shape: the least a face you see may face you, as the cosine. Bent
/// past the edge, a leaf would mirror the sky as fully as still water does at a slant, and a whole card turns milky.
uniform float least_facing : hint_range(0.0, 0.8) = 0.0;
uniform vec3 dry_colour : source_color = vec3(0.36, 0.22, 0.10);
uniform float alpha_cut : hint_range(0.05, 0.95) = 0.45;
/// For cards of many leaves: past the distance where a leaf is a pixel or two wide, how far the cut varies from texel to
/// texel. 0 keeps one cut and grows alpha with distance instead, which is right for a card of one leaf (it would thin
/// out) and wrong for a sprig (its gaps close and it reads as one big leaf). At 1 the share of pixels drawn is the
/// share the leaves cover (after Wyman and McGuire, "Hashed Alpha Testing", 2017). The pattern is fixed to the card.
uniform float cut_spread : hint_range(0.0, 1.0) = 0.0;
uniform float wind_amplitude = 0.012;
uniform float wind_speed = 1.1;
uniform vec3 wind_direction = vec3(1.0, 0.0, 0.35);

varying flat float v_dry;
varying flat float v_open;
varying flat vec3 v_tint;
varying float v_sky;  // share of the sky a point of the plant sees

varying flat float dissolved;
varying flat float dissolved_in;

void vertex() {
	vec3 viewer = MAIN_CAM_INV_VIEW_MATRIX[3].xyz;
	dissolved = dissolve_share(dissolve, viewer, false);
	dissolved_in = dissolve_in_share(dissolve, dissolve_in, viewer);
	v_dry = 0.0;
	v_open = 1.0;
	v_tint = vec3(1.0);
	float phase = 0.0;
	float strength = 1.0;
	if (instanced) {
		float cell = floor(INSTANCE_CUSTOM.x + 0.5);
		vec2 grid = vec2(atlas_grid);
		UV = (UV + vec2(mod(cell, grid.x), floor(cell / grid.x))) / grid;
		phase = INSTANCE_CUSTOM.y;
		v_dry = INSTANCE_CUSTOM.z;
		strength = INSTANCE_CUSTOM.w;
		v_tint = COLOR.rgb;
		v_open = COLOR.a;
	}
	v_sky = instanced ? 1.0 : 1.0 - clamp(UV2.x, 0.0, 1.0) * crown_shade;
	// A slow gust that travels, and a flutter of each leaf about its stalk (the mesh origin).
	vec3 at = MODEL_MATRIX[3].xyz;
	float gust = sin(TIME * wind_speed + dot(at, vec3(0.7, 0.3, 0.5)) + phase * 1.5);
	float flutter = sin(TIME * wind_speed * 4.3 + phase * TAU);
	float reach = instanced ? length(VERTEX) : max(VERTEX.y, 0.0);
	vec3 push = normalize(wind_direction) * (gust * 0.7 + flutter * 0.3) * wind_amplitude * strength * (instanced ? 1.0 : reach);
	push *= instanced ? smoothstep(0.0, 1.0, UV2.x) : 1.0;
	VERTEX += (inverse(mat3(MODEL_MATRIX)) * push);
}

void fragment() {
	if (lod_dissolved(dissolved, FRAGCOORD.xy, false) || lod_dissolved(dissolved_in, FRAGCOORD.xy, true)) {
		discard;
	}
	vec4 leaf = texture(albedo_texture, UV);
	// Mips average alpha down and far leaves would thin out: sharpen about the cut by the texel footprint.
	vec2 texel = UV * vec2(textureSize(albedo_texture, 0));
	float level = max(0.0, 0.5 * log2(max(dot(dFdx(texel), dFdx(texel)), dot(dFdy(texel), dFdy(texel)))));
	ALPHA = clamp(leaf.a * (1.0 + level * 0.25), 0.0, 1.0);
	ALPHA_SCISSOR_THRESHOLD = alpha_cut;
	ALPHA_ANTIALIASING_EDGE = 0.3;
	ALPHA_TEXTURE_COORDINATE = texel;
	float far = cut_spread > 0.0 ? smoothstep(1.0, 3.0, level) : 0.0;
	if (far > 0.0) {
		vec2 cell = floor(texel * exp2(-floor(level)));
		float hash = fract(52.9829189 * fract(dot(cell, vec2(0.06711056, 0.00583715))));
		if (leaf.a < mix(alpha_cut, clamp(0.5 + (hash - 0.5) * cut_spread, 0.02, 0.98), far)) {
			discard;
		}
		// Cut here, once: the engine's edge smoothing would grow what is left by the mip again and lose half of it.
		ALPHA = 1.0;
		ALPHA_SCISSOR_THRESHOLD = 0.0;
		ALPHA_ANTIALIASING_EDGE = 0.0;
	}

	vec3 colour = leaf.rgb * tint.rgb * v_tint;
	float luma = dot(colour, vec3(0.2126, 0.7152, 0.0722));
	colour = max(mix(vec3(luma), colour, saturation), vec3(0.0));
	// Drying starts at the rim and the tip and takes the green out, keeping the scan's veins.
	float dry = clamp(v_dry * 1.25 - (1.0 - leaf.a) * 0.1, 0.0, 1.0);
	colour = mix(colour, dry_colour * (0.35 + luma * 4.0), dry);
	if (!FRONT_FACING) {
		colour = mix(colour, vec3(luma) * vec3(0.95, 1.05, 0.85), 0.25) * 1.1;
	}
	ALBEDO = colour;
	float away = least_facing - dot(NORMAL, VIEW);
	if (least_facing > 0.0 && away > 0.0) {
		NORMAL = normalize(NORMAL + VIEW * away);
	}
	NORMAL_MAP = texture(normal_texture, UV).xyz;
	NORMAL_MAP_DEPTH = FRONT_FACING ? normal_strength : -normal_strength;
	float gloss = pow(pow(roughness, 4.0) + 2.0 * facing_spread * smoothstep(0.0, 3.0, level), 0.25);
	ROUGHNESS = mix(min(gloss, 1.0), 0.9, max(dry, FRONT_FACING ? 0.0 : 0.6));
	SPECULAR = mix(specular, 0.12, dry);
	AO = mix(0.12, 1.0, v_open) * v_sky;
	AO_LIGHT_AFFECT = instanced ? 0.6 : 0.0;  // a plant mesh has its own shadows
	vec3 through = colour / max(max(colour.r, colour.g), 0.02);
	BACKLIGHT = through * transmission_tint * transmission * sqrt(max(luma, 0.0)) * mix(1.0, 0.2, dry);
}
