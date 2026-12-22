// How raindrops take light, for the streaks and the splashes of AaaRain. A drop is a fish-eye lens: it shows nearly all
// that is behind it, upside down, blurred over its streak to one brightness. That is why rain is bright before a dark
// wall and all but gone before the sky it is lit by.

void fragment() {
	// The ambient light round the way we look, leaning up: there is more to see in the sky than on the ground.
	NORMAL = normalize(-VIEW + 0.6 * (VIEW_MATRIX * vec4(0.0, 1.0, 0.0, 0.0)).xyz);
	ALBEDO = vec3(0.94); // the rest is reflected away at its rim
	ROUGHNESS = 1.0;
	SPECULAR = 0.0;
	ALPHA = drop_cover(UV);
}

void light() {
	// Lamps go through a drop and come out mostly forward: rain glows between the eye and a lamp, and little beside it.
	float forward = dot(-LIGHT, VIEW);
	const float G = 0.78;
	float lobe = (1.0 - G * G) / pow(1.0 + G * G - 2.0 * G * forward, 1.5);
	DIFFUSE_LIGHT += LIGHT_COLOR * ATTENUATION * (0.9 * lobe + 0.1) / (4.0 * PI);
}
