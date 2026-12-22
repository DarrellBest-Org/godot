shader_type spatial;
// Straw: cured grass seen by the field, lit as the field's surface rather than blade by blade (thin blades facing every
// way would shade to noise and read as dark stubble).
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, alpha_to_coverage;

uniform sampler2D alpha_texture : hint_default_white, filter_linear_mipmap_anisotropic, repeat_disable;
uniform vec3 foot_colour : source_color = vec3(0.40, 0.34, 0.24);
uniform vec3 tip_colour : source_color = vec3(0.78, 0.71, 0.54);
uniform float blade_height = 0.09;  // of the mesh, metres

varying flat vec3 v_tint;
varying float v_height;

void vertex() {
	v_tint = COLOR.rgb;
	v_height = clamp(VERTEX.y / blade_height, 0.0, 1.0);
	vec3 up = normalize((inverse(MODEL_MATRIX) * vec4(0.0, 1.0, 0.0, 0.0)).xyz);
	NORMAL = normalize(mix(normalize(NORMAL), up, 0.85));
}

void fragment() {
	vec2 texel = UV * vec2(textureSize(alpha_texture, 0));
	float level = max(0.0, 0.5 * log2(max(dot(dFdx(texel), dFdx(texel)), dot(dFdy(texel), dFdy(texel)))));
	ALPHA = clamp(texture(alpha_texture, UV).r * (1.0 + level * 0.25), 0.0, 1.0);
	ALPHA_SCISSOR_THRESHOLD = 0.35;
	ALPHA_ANTIALIASING_EDGE = 0.3;
	ALPHA_TEXTURE_COORDINATE = texel;
	NORMAL = FRONT_FACING ? NORMAL : -NORMAL;
	ALBEDO = mix(foot_colour, tip_colour, v_height) * v_tint;
	AO = mix(0.35, 1.0, v_height);
	AO_LIGHT_AFFECT = 0.6;
	ROUGHNESS = 0.8;
	SPECULAR = 0.2;
}
