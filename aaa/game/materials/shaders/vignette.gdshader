// Lens vignette: darkens toward the frame's corners, as a real lens does. Drawn over the 3D view.
shader_type canvas_item;

uniform float strength : hint_range(0.0, 1.0) = 0.45;
uniform float softness : hint_range(0.05, 1.5) = 0.75;

void fragment() {
	vec2 centered = (UV - 0.5) * vec2(1.0, 0.75);
	float falloff = smoothstep(0.75 - softness * 0.5, 0.75 + softness * 0.3, length(centered) * 1.6);
	COLOR = vec4(0.0, 0.0, 0.0, falloff * strength);
}
