shader_type spatial;
render_mode diffuse_burley, specular_schlick_ggx, sss_mode_skin;
// Skin. Needs AaaSkinScatter on the Compositor for its subsurface light (without it the skin still shades, unscattered).
//
// Oily spots (nose, forehead, lips) are smoother. Godot's clearcoat is no use for the oil: it ignores pores, so skin
// looks like plastic. Pores come from a tiled detail normal over the head's own normal map. Thin parts (ears, nostrils) let
// light through by the thickness seen from the light's shadow map: lights need shadows on for it.

#include "res://addons/aaa_character/shaders/rig.gdshaderinc"

group_uniforms surface;
uniform sampler2D albedo_texture : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform vec4 albedo_tint : source_color = vec4(1.0);
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float normal_strength : hint_range(0.0, 2.0) = 1.0;
/** Red: roughness multiplier around 0.5. Green: how oily the spot is. Blue: cavity (0 in pores and folds), for shine and light from the sky. */
uniform sampler2D surface_texture : hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_surface_texture = false;
uniform float roughness : hint_range(0.0, 1.0) = 0.5;
uniform float specular : hint_range(0.0, 1.0) = 0.42;

/** How much smoother the oily spots are. */
uniform float oil : hint_range(0.0, 1.0) = 0.25;

group_uniforms folds;
/** Wrinkles fully formed: normal in red and green, light left in the valleys in blue. The face rig says where and how
 *  much of them an expression brings out. */
uniform sampler2D fold_texture : filter_linear_mipmap_anisotropic, repeat_enable;
uniform float fold_strength : hint_range(0.0, 2.0) = 0.0;

group_uniforms pores;
uniform sampler2D pore_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
/** With a surface texture, spots without any oil (nails, plain skin at a neck) have none. */
uniform float pore_strength : hint_range(0.0, 2.0) = 0.0;
uniform float pore_tiling = 12.0;

group_uniforms scatter;
/** Which of AaaSkinScatter's profiles this skin uses. */
uniform int profile : hint_range(0, 3) = 0;
/** Light through thin parts: 4 comes closest to path-traced skin, 0 is none. */
uniform float transmission : hint_range(0.0, 4.0) = 4.0;
/** Colour of that light. Godot's own profile lets too much green and blue through a nose or an ear. */
uniform vec3 transmission_tint = vec3(1.0, 0.45, 0.3);

const vec3 LUMINANCE = vec3(0.2126, 0.7152, 0.0722);
// Godot's skin transmittance profile is in millimetres for this depth (its 8.25 / depth, with depth in metres).
const float LIFE_SIZE_DEPTH = 0.00825;

varying float folded;
varying float shine;  // less towards a body that another shader draws (neck.py)

void vertex() {
	folded = rig_mesh(UV2.x, UV2.y, CUSTOM0.x, VERTEX, NORMAL);
	shine = 1.0 - clamp(CUSTOM0.y, 0.0, 1.0);
}

void fragment() {
	vec3 colour = texture(albedo_texture, UV).rgb * albedo_tint.rgb;
	float shown = clamp((folded - 0.1) * 1.2, 0.0, 1.2) * fold_strength;  // folds start late, then deepen
	vec3 folds = shown > 0.0 ? texture(fold_texture, UV).rgb : vec3(0.5, 0.5, 1.0);
	colour *= 1.0 - shown * (1.0 - folds.b);
	vec3 surface = use_surface_texture ? texture(surface_texture, UV).rgb : vec3(0.5, 0.0, 1.0);
	ALBEDO = colour;
	ROUGHNESS = clamp(roughness * surface.r * 2.0 * (1.0 - oil * surface.g), 0.05, 1.0);
	SPECULAR = specular * surface.b * shine;
	AO = surface.b;
	// Shadow maps are pushed off the surface and leave a nostril in the sun: deep hollows shut lamps out themselves.
	AO_LIGHT_AFFECT = 0.85 * smoothstep(0.3, 0.05, surface.b);

	vec2 bump = (texture(normal_texture, UV).xy * 2.0 - 1.0) * normal_strength;
	bump += (texture(pore_normal, UV * pore_tiling).xy * 2.0 - 1.0) * pore_strength * (use_surface_texture ? smoothstep(0.0, 0.1, surface.g) : 1.0);
	bump += (folds.xy * 2.0 - 1.0) * shown;
	NORMAL_MAP = vec3(bump * 0.5 + 0.5, 1.0);

	// The scatter pass reads this from alpha: 4 + profile + albedo luminance (kept off the ends so it never rounds over).
	float code = 4.0 + float(profile) + clamp(dot(colour, LUMINANCE), 0.02, 0.98);
	SSS_STRENGTH = -code;  // skin mode writes it negated
	SSS_TRANSMITTANCE_COLOR = vec4(transmission_tint, -transmission / code);
	SSS_TRANSMITTANCE_DEPTH = LIFE_SIZE_DEPTH;
	SSS_TRANSMITTANCE_BOOST = 0.0;
}
