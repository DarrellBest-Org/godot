shader_type sky;
// Draws what aaa_sky's compute shaders worked out: the clear sky table, the sun's disc, and the cloud dome. Made
// and fed by AaaSky; the physics is in air.glslinc.

uniform sampler2D sky_view : filter_linear, repeat_disable;
uniform sampler2D transmittance : filter_linear, repeat_disable;
uniform sampler2D clouds_now : filter_linear, repeat_disable;
uniform sampler2D clouds_before : filter_linear, repeat_disable;
uniform bool has_clouds = false;
uniform float clouds_fade = 1.0; // from the dome before to the dome now
uniform vec3 shift_now = vec3(0.0); // how far clouds have come toward the eye since each dome was drawn, km
uniform vec3 shift_before = vec3(0.0);
uniform float cloud_height = 1.5; // km above the eye, where that shift is seen
uniform mat3 to_rgb = mat3(1.0); // columns: red, green and blue rows of the wavelength matrix, first three wavelengths
uniform vec3 to_rgb_last = vec3(0.0); // the fourth wavelength
uniform vec4 solar = vec4(1.0);
uniform vec3 sun = vec3(0.0, 1.0, 0.0);
uniform float eye_height = 0.0; // km
uniform float sun_radius = 0.00465; // radians
uniform float disc_limit = 400.0; // brightest the disc is drawn
uniform vec3 night : source_color = vec3(0.0); // what is left when the sun is far below

const float GROUND = 6360.0;
const float AIR = 100.0;

vec3 colour(vec4 light) {
	return light.xyz * to_rgb + light.w * to_rgb_last;
}

vec4 clear_sky(vec3 eye) {
	vec2 size = vec2(textureSize(sky_view, 0));
	vec2 flat_sun = sun.xz / max(length(sun.xz), 1e-5);
	vec2 flat_eye = eye.xz / max(length(eye.xz), 1e-5);
	float azimuth = acos(clamp(dot(flat_sun, flat_eye), -1.0, 1.0));
	float above = asin(clamp(eye.y, -1.0, 1.0)) + acos(GROUND / (GROUND + max(eye_height, 0.0)));
	vec2 unit = vec2(azimuth / PI, 0.5 + 0.5 * sign(above) * sqrt(abs(above) / (0.5 * PI)));
	return textureLod(sky_view, (clamp(unit, 0.0, 1.0) * (size - 1.0) + 0.5) / size, 0.0);
}

vec2 dome_uv(vec3 eye) {
	eye /= abs(eye.x) + abs(eye.y) + abs(eye.z);
	return vec2(eye.x + eye.z, eye.x - eye.z) * 0.5 + 0.5;
}

vec3 shifted(vec3 eye, vec3 shift) {
	// Only as far as the horizon allows: there the clouds are too far away to have moved.
	vec3 at = eye * (cloud_height / max(eye.y, 0.02)) + shift;
	return normalize(vec3(at.x, max(at.y, 1e-4), at.z));
}

vec4 clouds(vec3 eye) {
	vec4 now = textureLod(clouds_now, dome_uv(shifted(eye, shift_now)), 0.0);
	if (clouds_fade >= 1.0) {
		return now;
	}
	return mix(textureLod(clouds_before, dome_uv(shifted(eye, shift_before)), 0.0), now, clouds_fade);
}

void sky() {
	vec3 light = max(colour(clear_sky(EYEDIR)), vec3(0.0)) + night;
	float horizon = -sqrt(max(1.0 - pow(GROUND / (GROUND + max(eye_height, 0.0)), 2.0), 0.0));
	float above = EYEDIR.y - horizon;
	// The disc stays out of the reflection and ambient maps: the sun's light node already gives that light.
	float off = distance(EYEDIR, sun);
	if (!AT_CUBEMAP_PASS && above > 0.0 && off < sun_radius * 1.1) {
		vec2 size = vec2(textureSize(transmittance, 0));
		vec2 unit = vec2(0.5 + 0.5 * sign(EYEDIR.y) * sqrt(abs(EYEDIR.y)), sqrt(clamp(eye_height / AIR, 0.0, 1.0)));
		vec4 left = textureLod(transmittance, (unit * (size - 1.0) + 0.5) / size, 0.0);
		float rim = clamp(1.0 - off * off / (sun_radius * sun_radius), 0.0, 1.0);
		vec3 disc = max(colour(left * solar), vec3(0.0)) / (PI * sun_radius * sun_radius);
		disc *= 0.4 + 0.6 * sqrt(rim); // the sun's edge is darker than its middle
		disc *= smoothstep(1.1, 0.95, off / sun_radius);
		light += disc * min(1.0, disc_limit / max(max(disc.r, disc.g), max(disc.b, 1e-6)));
	}
	if (has_clouds && EYEDIR.y > 0.0) {
		vec4 cloud = clouds(EYEDIR);
		// The dome's rim is the horizon itself, where only haze is left.
		light = mix(light, light * cloud.a + cloud.rgb, smoothstep(0.0, 0.01, EYEDIR.y));
	}
	COLOR = light;
}
