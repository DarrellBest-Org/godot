#[compute]
#version 450
// One tile of the cloud dome: what the clouds send to the eye from every direction above the horizon (linear sRGB,
// already behind the haze in front of them) and how much sky shows through. The dome is an octahedral map of the
// upper half of the world, centred on the eye; a frame draws a few tiles, so the cost is spread out.

// air.glslinc 24f96049c831
#include "air.glslinc"
// cloud_shape.glslinc 580b5127d62f
#include "cloud_shape.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D transmittance;
layout(set = 0, binding = 2) uniform sampler2D multiple;
layout(set = 0, binding = 3) uniform sampler2D sky_view;
layout(set = 0, binding = 5) uniform sampler2D other_view; // the sky by the other lamp: the moon by day, the sun at night
layout(set = 0, binding = 4, rgba16f) uniform restrict writeonly image2D result;
layout(push_constant, std430) uniform Push {
	ivec2 origin;
	ivec2 extent;
	int max_steps;
	int pad_a;
	int pad_b;
	int pad_c;
}
push;

const float FAR = 90.0;

vec3 dome_direction(vec2 uv) {
	vec2 q = uv * 2.0 - 1.0;
	vec2 flat_part = vec2(q.x + q.y, q.x - q.y) * 0.5;
	return normalize(vec3(flat_part.x, 1.0 - abs(flat_part.x) - abs(flat_part.y), flat_part.y));
}

float lobe(float nu, float g) {
	float g2 = g * g;
	return (1.0 - g2) / (4.0 * PI * pow(1.0 + g2 - 2.0 * g * nu, 1.5));
}

// Mean light of the sky's upper half, by both lamps (the other one's map is only turned the wrong way round, which
// a mean does not mind).
vec4 sky_mean() {
	vec2 size = vec2(textureSize(sky_view, 0));
	vec4 sum = vec4(0.0);
	for (int i = 0; i < 12; i++) {
		float up = (float(i) + 0.5) / 12.0;
		float turn = float(i) * 2.399963;
		float side = sqrt(1.0 - up * up);
		vec2 uv = sky_uv(vec3(side * cos(turn), up, side * sin(turn)), size);
		sum += textureLod(sky_view, uv, 0.0) + textureLod(other_view, uv, 0.0);
	}
	return sum / 12.0;
}

// Rain falling out of a storm's towers, seen from outside it: grey streaks from the base to the ground. The first
// kilometres are left to the game's own rain and to the haze.
void rain_shafts(vec3 eye, float height, float base, vec4 sky, inout vec4 light, inout float clear, inout float depth,
		inout float seen) {
	const int STEPS = 20;
	const float NEAR = 1.2;
	const float REACH = 40.0;
	// Under the clouds there is only the light their undersides send down.
	float thick = 0.5 * p.clouds.w * p.clouds.y;
	vec4 under = 0.2 * sun_through(transmittance, p.clouds.x + p.clouds.y, p.sun.y) * max(p.sun.y, 0.0) * p.solar + sky;
	under *= mix(0.24, 0.24 / (1.0 + 0.012 * thick), p.clouds.z);
	under *= 1.0 - 0.6 * p.mid.z; // see `anvil`
	under += p.city * p.air.z * 0.5;
	for (int i = 0; i < STEPS; i++) {
		// The same distances in every direction, so that a streak stays one streak from top to bottom.
		float a = float(i) / float(STEPS);
		float b = float(i + 1) / float(STEPS);
		float from = NEAR + (REACH - NEAR) * a * a;
		float to = NEAR + (REACH - NEAR) * b * b;
		if (from >= base || clear < 0.02) {
			break;
		}
		float t = 0.5 * (from + to);
		float fallen = p.clouds.x - height_at(height, eye.y, min(t, base));
		// Drops trail behind the cloud that lets them go.
		vec2 place = p.cloud_shift.zw + eye.xz * t - p.cloud_shift.xy - vec2(0.45, 0.18) * fallen;
		float gather = textureLod(cloud_weather, vec3(place / p.cloud_look.x, 0.5), 0.0).x;
		float hill = textureLod(cloud_weather, vec3(place / (p.cloud_look.y * 8.0), 0.5), 0.0).y;
		float heavy = remap01(tower_at(gather, hill), 0.95 - 0.4 * p.mid.w, 1.2 - 0.3 * p.mid.w);
		if (heavy > 0.0) {
			float streak = textureLod(cloud_detail, vec3(place / 1.9, 0.3), 0.0).x;
			float loss = 1.5 * heavy * p.mid.w * (0.1 + 2.4 * remap01(streak, 0.4, 0.8)) * smoothstep(NEAR, 4.0, t);
			float left = exp(-loss * (min(to, base) - from));
			float gain = clear * (1.0 - left);
			light += under * (1.0 - 0.4 * heavy) * gain;
			depth += t * gain;
			seen += gain;
			clear *= left;
		}
	}
}

// The share of the sun that altocumulus lets through to low clouds, straight on or scattered forward.
float veil_over(vec2 place, float here) {
	if (p.mid.y <= 0.0 || p.mid.x <= here) {
		return 1.0;
	}
	float slant = 1.0 / max(p.sun.y, 0.15);
	float thick = mid_cloud(place + p.sun.xz * slant * (p.mid.x - here), 0.5) * slant;
	return max(exp(-thick), 1.0 / (1.0 + 0.13 * thick) * (1.0 - exp(-thick)));
}

void main() {
	if (any(greaterThanEqual(ivec2(gl_GlobalInvocationID.xy), push.extent))) {
		return;
	}
	ivec2 at = push.origin + ivec2(gl_GlobalInvocationID.xy);
	vec3 eye = dome_direction((vec2(at) + 0.5) / vec2(imageSize(result)));
	float height = min(p.air.w, p.clouds.x - 0.05);
	float mu = eye.y;
	float nu = dot(eye, p.sun.xyz);
	float r = GROUND + height;

	vec4 sky = sky_mean();
	float sun_height = max(p.sun.y, 0.0);
	vec4 ground_sun = p.solar * sun_through(transmittance, 0.0, p.sun.y) * sun_height * (1.0 - 0.6 * p.clouds.z) * (1.0 - 0.7 * p.mid.z);
	vec4 ground = p.air.z * (ground_sun / PI + sky * (1.0 - 0.5 * p.clouds.z));
	city_ahead = toward_city(eye);

	// A storm's top spreads out over its surroundings and takes light off all that stands below.
	float anvil = 1.0 - 0.6 * p.mid.z;

	vec4 light = vec4(0.0);
	float clear = 1.0;
	float depth = 0.0; // mean distance of what was seen
	float seen = 0.0;

	float begin = to_shell(height, mu, p.clouds.x);
	float end = min(to_shell(height, mu, p.clouds.x + p.clouds.y), FAR);
	// A fixed pattern hides the slices; one per texel, so the dome never crawls.
	float dither = fract(sin(dot(vec2(at), vec2(12.9898, 78.233))) * 43758.5453);
	if (p.clouds.z > 0.0 && p.mid.w > 0.0) {
		rain_shafts(eye, height, to_shell(height, mu, p.clouds.x + 0.15), sky, light, clear, depth, seen);
	}
	if (p.clouds.z > 0.0 && begin < end) {
		// How sharp the sun's glow through thin cloud is: a strong forward lobe over a weak backward one.
		float single = mix(lobe(nu, -0.2), lobe(nu, 0.82), 0.65);
		float t = begin;
		float stride = 0.0;
		bool inside = false;
		int empty = 0;
		float veil = -1.0; // what altocumulus over the first cloud met leaves of the sun
		for (int i = 0; i < push.max_steps && t < end && clear > 0.005; i++) {
			// Steps grow with distance, as texels do.
			float fine = 0.013 + 0.0035 * t;
			stride = inside ? fine : fine * 2.5;
			if (i == 0) {
				t += fine * dither;
			}
			float here = height_at(height, mu, t);
			vec2 place = p.cloud_shift.zw + eye.xz * t;
			float amount = cloud_at(place, here, inside);
			if (!inside) {
				if (amount > 0.0) {
					if (veil < 0.0) {
						veil = veil_over(place, here) * anvil;
					}
					inside = true;
					empty = 0;
					t = max(t - stride + fine, begin); // step back and look closely
					continue;
				}
				t += stride;
				continue;
			}
			empty = amount > 0.0 ? 0 : empty + 1;
			if (empty > 5) {
				inside = false;
			}
			if (amount > 0.0) {
				float top = cloud_top;
				float thin = exp2(0.6 * p.mid.z - 4.0 * (1.0 - cloud_bulk));
				float loss = amount * p.clouds.w;
				// How much cloud stands between here and the sun.
				float shade = 0.0;
				float reach = 0.0;
				float sun_mu = (r * p.sun.y + t * nu) / (GROUND + here);
				for (int j = 0; j < 7; j++) {
					float leg = 0.025 * pow(1.75, float(j));
					float s = reach + leg * 0.5;
					shade += cloud_at(place + p.sun.xz * s, height_at(here, sun_mu, s), j < 3) * leg;
					reach += leg;
				}
				shade *= p.clouds.w * thin;
				vec4 sun_here = p.solar * sun_through(transmittance, here, sun_mu) * veil;
				// Light scattered once, then the diffuse glow it builds up inside: brightest a little way in,
				// falling off slowly with depth (two-stream diffusion with cloud droplets' forward scattering).
				float glow = 2.5 * (1.0 - 0.6 * exp(-0.5 * shade)) / (1.0 + 0.2 * shade) / (4.0 * PI);
				vec4 source = sun_here * (single * exp(-shade) + 0.8 * lobe(nu, 0.55) * exp(-0.3 * shade) + glow * exp(-WATER * shade));
				float up = clamp((here - p.clouds.x) / p.clouds.y, 0.0, 1.0);
				float over = max(top - up, 0.0) * p.clouds.y * p.clouds.w * 0.5 * thin;
				vec4 below = ground + p.city * city_at(t * sqrt(1.0 - mu * mu), t * city_ahead, 0.0, 1.0);
				source += sky * 0.7 / (1.0 + 0.2 * over) + below * (1.0 - up) * (1.0 - up) * 0.5;
				float left = exp(-loss * fine);
				float gain = clear * (1.0 - left);
				light += source * gain;
				depth += t * gain;
				seen += gain;
				clear *= left;
			}
			t += fine;
		}
	}

	clear = max(clear - 0.005, 0.0) / 0.995; // the march stops there; nothing of the sun may shine through

	float middle = to_shell(height, mu, p.mid.x);
	if (p.mid.y > 0.0 && middle < 160.0 && clear > 0.0) {
		vec2 place = p.cloud_shift.zw + eye.xz * middle;
		// A texel covers this much of the sheet; its cloudlets are about 0.35 km wide.
		float texel = 2.5 * middle / (float(imageSize(result).x) * max(mu, 0.02));
		float blur = smoothstep(0.1, 0.5, texel);
		float thick = mid_cloud(place, blur);
		if (thick > 0.0) {
			float sun_mu = (r * p.sun.y + middle * nu) / (GROUND + p.mid.x);
			// The side of a cloudlet that faces the sun is in front of less cloud.
			float toward = mid_cloud(place + p.sun.xz / max(sun_mu, 0.3) * 0.1, blur);
			float shade = 0.25 * thick + 0.6 * toward / max(sun_mu, 0.2);
			float left = exp(-thick * min(1.0 / max(mu, 0.08), 6.0));
			float glow = 2.5 * (1.0 - 0.6 * exp(-0.5 * shade)) / (1.0 + 0.2 * shade) / (4.0 * PI);
			vec4 source = anvil * p.solar * sun_through(transmittance, p.mid.x, sun_mu) *
					(0.65 * lobe(nu, 0.82) * exp(-shade) + 0.8 * lobe(nu, 0.55) * exp(-0.3 * shade) + glow);
			source += sky * 0.7 / (1.0 + 0.1 * thick) + ground * 0.25;
			float gain = clear * (1.0 - left);
			light += source * gain;
			depth += middle * gain;
			seen += gain;
			clear *= left;
		}
	}

	// High ice cloud: one thin sheet, combed into streaks by the wind.
	float sheet = to_shell(height, mu, p.cirrus.x);
	if (p.cirrus.y > 0.0 && sheet < 220.0) {
		vec2 place = (p.cloud_shift.zw + eye.xz * sheet - p.cloud_shift.xy * 1.6) / p.cirrus.z;
		vec4 bend = textureLod(cloud_weather, vec3(place * 0.21, 0.5), 0.0);
		vec2 along = place * vec2(0.35, 1.0) + (vec2(bend.w, bend.x) - 0.5) * 0.12;
		float wisp = textureLod(cloud_weather, vec3(along, 0.5), 0.0).z;
		wisp = wisp * 0.6 + 0.4 * textureLod(cloud_weather, vec3(along * vec2(2.7, 6.1) + 0.31, 0.5), 0.0).z;
		float thick = pow(remap01(wisp, 0.62 - 0.35 * p.cirrus.y, 0.95), 1.6) * (0.4 + bend.x) * 1.1 * p.cirrus.y;
		float slant = min(1.0 / max(mu, 0.08), 8.0);
		float left = exp(-thick * slant);
		float sun_mu = (r * p.sun.y + sheet * nu) / (GROUND + p.cirrus.x);
		vec4 source = p.solar * sun_through(transmittance, p.cirrus.x, sun_mu) * (0.55 * lobe(nu, 0.75) + 0.07) + sky * 0.6;
		float gain = clear * (1.0 - left);
		light += source * gain;
		depth += sheet * gain;
		seen += gain;
		clear *= left;
	}

	// The air in front of the clouds.
	if (seen > 0.0) {
		vec4 haze = vec4(0.0);
		vec4 through = vec4(1.0);
		march_air(transmittance, multiple, height, mu, nu, 0.0, depth / seen, 8, false, haze, through);
		light = light * through + haze * p.solar * (1.0 - clear);
	}
	imageStore(result, at, vec4(max(to_rgb(light), vec3(0.0)), clear));
}
