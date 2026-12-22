shader_type spatial;
// A whole scanned plant (weed, grass tuft, moss sprig) drawn many times by a MultiMesh: the scan's albedo with its
// opacity in a map of its own, light through the leaves, wind that grows with height.
//
// MultiMesh instance data: COLOR.rgb tint, COLOR.a openness to the light (0 buried .. 1 outside);
// INSTANCE_CUSTOM y wind phase 0..1, z dryness 0..1, w wind strength 0..1.
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, specular_schlick_ggx, alpha_to_coverage;

uniform sampler2D albedo_texture : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D alpha_texture : hint_default_white, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap_anisotropic, repeat_disable;
uniform vec3 transmission_tint : source_color = vec3(0.86, 0.95, 0.30);
uniform float transmission : hint_range(0.0, 4.0) = 0.25;
/// Scans of lush plants are greener than what lives indoors on dust.
uniform float saturation : hint_range(0.0, 1.5) = 0.72;
uniform float roughness : hint_range(0.0, 1.0) = 0.6;
uniform vec3 dry_colour : source_color = vec3(0.42, 0.31, 0.17);
uniform float alpha_cut : hint_range(0.05, 0.95) = 0.4;
/// Mesh height in metres at which the plant is all "open"; its foot is in its own shade below it.
uniform float shade_height = 0.05;
uniform float wind_amplitude = 0.006;
uniform float wind_speed = 1.3;

varying flat vec3 v_tint;
varying flat float v_open;
varying flat float v_dry;
varying float v_height;

void vertex() {
	v_tint = COLOR.rgb;
	v_open = COLOR.a;
	v_dry = INSTANCE_CUSTOM.z;
	v_height = clamp(VERTEX.y / shade_height, 0.0, 1.0);
	float phase = INSTANCE_CUSTOM.y * TAU;
	float sway = sin(TIME * wind_speed + phase) + 0.3 * sin(TIME * wind_speed * 3.7 + phase * 2.0);
	VERTEX.xz += vec2(0.8, 0.6) * sway * wind_amplitude * INSTANCE_CUSTOM.w * v_height * v_height;
}

void fragment() {
	vec2 texel = UV * vec2(textureSize(alpha_texture, 0));
	float level = max(0.0, 0.5 * log2(max(dot(dFdx(texel), dFdx(texel)), dot(dFdy(texel), dFdy(texel)))));
	ALPHA = clamp(texture(alpha_texture, UV).r * (1.0 + level * 0.25), 0.0, 1.0);
	ALPHA_SCISSOR_THRESHOLD = alpha_cut;
	ALPHA_ANTIALIASING_EDGE = 0.3;
	ALPHA_TEXTURE_COORDINATE = texel;
	vec3 colour = texture(albedo_texture, UV).rgb * v_tint;
	float luma = dot(colour, vec3(0.2126, 0.7152, 0.0722));
	colour = mix(vec3(luma), colour, saturation);
	colour = mix(colour, dry_colour * (0.3 + luma * 4.5), v_dry);
	ALBEDO = colour;
	NORMAL_MAP = texture(normal_texture, UV).xyz;
	NORMAL_MAP_DEPTH = FRONT_FACING ? 1.0 : -1.0;
	ROUGHNESS = mix(roughness, 0.9, v_dry);
	SPECULAR = 0.3;
	AO = mix(0.2, 1.0, v_height) * mix(0.4, 1.0, v_open);
	AO_LIGHT_AFFECT = 0.5;
	vec3 through = colour / max(max(colour.r, colour.g), 0.02);
	BACKLIGHT = through * transmission_tint * transmission * sqrt(max(luma, 0.0)) * mix(1.0, 0.25, v_dry) * v_height;
}
