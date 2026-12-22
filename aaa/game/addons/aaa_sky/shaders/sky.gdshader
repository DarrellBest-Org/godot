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
uniform bool has_night = false; // everything below
uniform sampler2D moon_view : filter_linear, repeat_disable; // the clear sky by moonlight
uniform vec3 moon = vec3(0.0, -1.0, 0.0); // toward the moon
uniform float moon_radius = 0.0045; // radians
uniform mat3 to_moon = mat3(1.0); // to the moon's own axes: z its near side, y its north
uniform vec3 moon_disc = vec3(0.0); // brightness of its full, average ground
uniform sampler2D moon_map : filter_linear_mipmap, repeat_enable; // its near side, 0.5 is average
uniform sampler2D star_cells : filter_nearest, repeat_disable; // made by stars.gd
uniform sampler2D star_list : filter_nearest, repeat_disable;
uniform mat3 to_stars = mat3(1.0); // to the catalogue's axes
uniform float star_scale = 0.0;
uniform sampler2D milky_way : repeat_enable, filter_linear;
uniform vec3 milky_way_most = vec3(0.0);
uniform vec3 airglow = vec3(0.0); // the night air's own light, straight up

const float GROUND = 6360.0;
const float AIR = 100.0;
const float STAR_REACH = 0.0045; // stars.gd

vec3 colour(vec4 light) {
	return light.xyz * to_rgb + light.w * to_rgb_last;
}

vec4 clear_sky(sampler2D view, vec3 lamp, vec3 eye) {
	vec2 size = vec2(textureSize(view, 0));
	vec2 flat_sun = lamp.xz / max(length(lamp.xz), 1e-5);
	vec2 flat_eye = eye.xz / max(length(eye.xz), 1e-5);
	float azimuth = acos(clamp(dot(flat_sun, flat_eye), -1.0, 1.0));
	float above = asin(clamp(eye.y, -1.0, 1.0)) + acos(GROUND / (GROUND + max(eye_height, 0.0)));
	vec2 unit = vec2(azimuth / PI, 0.5 + 0.5 * sign(above) * sqrt(abs(above) / (0.5 * PI)));
	return textureLod(view, (clamp(unit, 0.0, 1.0) * (size - 1.0) + 0.5) / size, 0.0);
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

// What the air lets through from outside it.
vec4 air_left(vec3 eye) {
	vec2 size = vec2(textureSize(transmittance, 0));
	vec2 unit = vec2(0.5 + 0.5 * sign(eye.y) * sqrt(abs(eye.y)), sqrt(clamp(eye_height / AIR, 0.0, 1.0)));
	return textureLod(transmittance, (unit * (size - 1.0) + 0.5) / size, 0.0);
}

// Each star is a small round spot about a pixel wide that carries its light whatever the pixel's size.
vec3 stars(vec3 eye, float pixel) {
	vec3 at = to_stars * eye;
	vec3 n = at / (abs(at.x) + abs(at.y) + abs(at.z));
	vec2 o = n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
	ivec2 cells = textureSize(star_cells, 0);
	vec2 found = texelFetch(star_cells, min(ivec2((o * 0.5 + 0.5) * vec2(cells)), cells - 1), 0).xy;
	int first = int(found.x) * 2;
	int width = textureSize(star_list, 0).x;
	float sigma = clamp(pixel * 0.55, 0.00004, STAR_REACH / 2.5);
	vec3 light = vec3(0.0);
	for (int i = 0; i < int(found.y); i++) {
		int texel = first + i * 2;
		vec3 away = texelFetch(star_list, ivec2(texel % width, texel / width), 0).xyz - at;
		float off = dot(away, away) / (sigma * sigma);
		if (off < 6.25) {
			texel++;
			light += texelFetch(star_list, ivec2(texel % width, texel / width), 0).rgb * exp(-0.5 * off);
		}
	}
	return light * star_scale / (2.0 * sigma * sigma);
}

// The stars too faint for the list, magnitude 8 to 11: as many as the Milky Way's glow says there are, at made-up places.
vec3 faint_stars(vec3 at, float pixel, float crowd) {
	const float CELLS = 640.0;
	vec3 n = at / (abs(at.x) + abs(at.y) + abs(at.z));
	vec2 o = n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
	vec2 cell = floor((o * 0.5 + 0.5) * CELLS);
	uvec2 seed = uvec2(cell) * uvec2(1597334677u, 3812015801u);
	uint mixed = (seed.x ^ seed.y) * 1597334677u;
	mixed = (mixed ^ (mixed >> 15u)) * 2246822519u;
	mixed ^= mixed >> 13u;
	uint more = mixed * 3266489917u;
	more ^= more >> 16u;
	if (float(mixed & 1023u) > 1023.0 * crowd) {
		return vec3(0.0);
	}
	vec2 place = (cell + 0.25 + 0.5 * vec2(float((mixed >> 10u) & 1023u), float((mixed >> 20u) & 1023u)) / 1023.0) / CELLS * 2.0 - 1.0;
	vec3 star = vec3(place, 1.0 - abs(place.x) - abs(place.y));
	if (star.z < 0.0) {
		star.xy = (1.0 - abs(star.yx)) * vec2(star.x >= 0.0 ? 1.0 : -1.0, star.y >= 0.0 ? 1.0 : -1.0);
	}
	vec3 away = normalize(star) - at;
	float sigma = clamp(pixel * 0.55, 0.00004, 0.0012);
	float lux = 1.4e-10 * pow(max(float(more & 1023u) / 1023.0, 0.045), -0.667);
	float warm = float((more >> 10u) & 1023u) / 1023.0;
	return mix(vec3(0.85, 0.98, 1.35), vec3(1.25, 0.96, 0.70), warm) *
			(lux * star_scale * exp(-0.5 * dot(away, away) / (sigma * sigma)) / (2.0 * sigma * sigma));
}

// The moon's disc: rgb its light, a how much of the pixel it covers.
vec4 moon_at(vec3 eye, float pixel) {
	vec3 across = (eye - moon * dot(eye, moon)) / moon_radius;
	float off = length(across);
	float edge = max(pixel / moon_radius, 1e-3);
	if (dot(eye, moon) < 0.0 || off > 1.0 + edge) {
		return vec4(0.0);
	}
	float toward = sqrt(max(1.0 - off * off, 0.0));
	vec3 ground = normalize(across - moon * toward);
	vec3 own = to_moon * ground;
	// Dust throws light back the way it came, so a full moon is as bright at its rim as in its middle.
	float lit = max(dot(ground, sun), 0.0);
	float shine = 2.0 * lit / max(lit + toward, 1e-4);
	float earthshine = 0.00008 * (1.0 + dot(moon, sun)) * 0.5;
	vec2 place = vec2(0.5 + atan(own.x, own.z) / (2.0 * PI), 0.5 - asin(clamp(own.y, -1.0, 1.0)) / PI);
	float size = float(textureSize(moon_map, 0).x) / (2.0 * PI);
	float rock = textureLod(moon_map, place, max(log2(size * edge), 0.0)).r * 2.0;
	return vec4(moon_disc * rock * (shine + earthshine), clamp((1.0 - off) / edge + 0.5, 0.0, 1.0));
}

void sky() {
	vec3 light = max(colour(clear_sky(sky_view, sun, EYEDIR)), vec3(0.0));
	float horizon = -sqrt(max(1.0 - pow(GROUND / (GROUND + max(eye_height, 0.0)), 2.0), 0.0));
	float above = EYEDIR.y - horizon;
	if (has_night) {
		light += max(colour(clear_sky(moon_view, moon, EYEDIR)), vec3(0.0));
	}
	if (has_night && above > 0.0) {
		vec3 kept = clamp(colour(air_left(EYEDIR) * solar) / max(colour(solar), vec3(1e-6)), vec3(0.0), vec3(1.0));
		// The glowing layer is 90 km up: a slanted look passes through more of it.
		// What the air below takes out of it on the way, it mostly scatters back from everywhere else.
		light += airglow * (kept / sqrt(1.0 - 0.9722 * (1.0 - EYEDIR.y * EYEDIR.y)) + 1.2 * (1.0 - kept));
		vec3 far = to_stars * EYEDIR;
		float unresolved = textureLod(milky_way, vec2(atan(far.y, far.x) / (2.0 * PI), 0.5 - asin(clamp(far.z, -1.0, 1.0)) / PI), 0.0).r;
		light += milky_way_most * kept * unresolved * unresolved;
		if (!AT_CUBEMAP_PASS) {
			float pixel = 0.5 * (length(dFdx(EYEDIR)) + length(dFdy(EYEDIR)));
			vec4 disc = moon_at(EYEDIR, pixel);
			light += kept * mix(stars(EYEDIR, pixel) + faint_stars(far, pixel, min(0.15 + 1.6 * unresolved * unresolved, 1.0)), disc.rgb, disc.a);
		}
	}
	// The disc stays out of the reflection and ambient maps: the sun's light node already gives that light.
	float off = distance(EYEDIR, sun);
	if (!AT_CUBEMAP_PASS && above > 0.0 && off < sun_radius * 1.1) {
		vec4 left = air_left(EYEDIR);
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
