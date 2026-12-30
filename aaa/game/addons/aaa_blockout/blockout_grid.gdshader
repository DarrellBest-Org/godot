shader_type spatial;
render_mode diffuse_burley, specular_schlick_ggx;

// World-metre blockout checker shader: UV1 is 1.0 unit per metre, so every major square is 1.0 m
// and every minor square is 0.25 m. Uses mid-range physically plausible albedo (0.28..0.52 linear).

uniform float grid_scale : hint_range(0.1, 10.0) = 1.0;
uniform float line_width : hint_range(0.002, 0.08) = 0.02;

void fragment() {
	vec2 p = UV * grid_scale;
	vec2 major_cell = floor(p);
	float checker = mod(major_cell.x + major_cell.y, 2.0);
	vec2 f_major = abs(fract(p - 0.5) - 0.5);
	vec2 f_minor = abs(fract(p * 4.0 - 0.5) - 0.5) * 0.25;
	float major_line = 1.0 - smoothstep(line_width * 0.6, line_width * 1.4, min(f_major.x, f_major.y));
	float minor_line = 1.0 - smoothstep(line_width * 0.25, line_width * 0.7, min(f_minor.x, f_minor.y));
	vec3 base = COLOR.rgb * mix(0.62, 0.74, checker);
	base = mix(base, base * 0.80, minor_line * 0.55);
	base = mix(base, base * 0.48, major_line * 0.85);
	ALBEDO = clamp(base, vec3(0.08), vec3(0.75));
	ROUGHNESS = 0.82;
	METALLIC = 0.0;
}
