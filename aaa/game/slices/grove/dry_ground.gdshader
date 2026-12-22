shader_type spatial;
// The field under and beyond the tufts: scanned dry mud up close, matted straw over most of it, in patches metres wide.
uniform sampler2D soil_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D soil_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D patches : filter_linear_mipmap, repeat_enable;
uniform vec3 soil_tint : source_color = vec3(0.78, 0.70, 0.58);
uniform vec3 straw : source_color = vec3(0.62, 0.56, 0.41);

varying vec2 v_at;

void vertex() {
	v_at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}

void fragment() {
	float grey = dot(texture(soil_albedo, v_at * 0.42).rgb, vec3(0.3, 0.6, 0.1));
	float wide = texture(patches, v_at * 0.011).r * 0.6 + texture(patches, v_at.yx * 0.043).r * 0.4;
	float grassed = smoothstep(0.32, 0.55, wide);
	vec3 colour = mix(soil_tint * grey * 2.2, straw * (0.55 + grey * 1.4), 0.35 + 0.6 * grassed);
	ALBEDO = colour * mix(0.82, 1.1, wide);
	NORMAL_MAP = texture(soil_normal, v_at * 0.42).xyz;
	ROUGHNESS = 0.92;
	SPECULAR = 0.2;
}
