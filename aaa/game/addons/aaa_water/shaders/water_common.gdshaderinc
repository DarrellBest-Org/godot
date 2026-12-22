// The physics every water shader shares: the wave field (surface, caustics), rain rings, exact Fresnel and the light
// path through a level body of water. No textures. All lengths are metres, "slope" is dh/dx and dh/dz.

const float WATER_IOR = 1.333;
const int WATER_WAVES = 32;

// One gravity-capillary wave each: wave vector (radians per metre, x and z), amplitude (m), phase (radians). The node
// advances the phases by the dispersion relation on the CPU, so there is no large TIME to lose precision in here.
uniform vec4 water_waves[WATER_WAVES];
// Slow patches of livelier and calmer water: x strength (0..1), y patch size (m), zw drift offset (m).
uniform vec4 water_patches = vec4(0.0, 2.5, 0.0, 0.0);
// Rain: x drops per square metre per second, y ring amplitude (m), z time (s, wrapped).
uniform vec4 water_rain = vec4(0.0);

float water_hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float water_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	return mix(mix(water_hash(i), water_hash(i + vec2(1.0, 0.0)), u.x),
			mix(water_hash(i + vec2(0.0, 1.0)), water_hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

float water_fbm(vec2 p, int octaves) {
	float sum = 0.0;
	float amp = 0.5;
	for (int i = 0; i < octaves; i++) {
		sum += amp * water_noise(p);
		p = mat2(vec2(1.62, 1.21), vec2(-1.21, 1.62)) * p + vec2(17.1, 9.7);
		amp *= 0.5;
	}
	return sum;
}

// Slope of the rings raindrops leave. Three overlapping grids of cells, one drop at a time in each cell; a ring fades
// out before it reaches its cell's edge, so no neighbours need looking up.
vec2 water_rain_slope(vec2 p) {
	if (water_rain.x <= 0.0) {
		return vec2(0.0);
	}
	const float CELL = 0.5;
	const float SPEED = 0.26;   // m/s, close to the slowest gravity-capillary wave (0.23 m/s)
	const float K = 251.0;      // 2.5 cm wavelength
	float period = max(3.0 / (water_rain.x * CELL * CELL), 0.8);
	vec2 slope = vec2(0.0);
	for (int layer = 0; layer < 3; layer++) {
		vec2 q = p / CELL + vec2(0.37, 0.61) * float(layer);
		vec2 cell = floor(q);
		float clock = water_rain.z / period + water_hash(cell + 31.0 * float(layer));
		vec2 key = cell + 7.3 * mod(floor(clock), 97.0);
		vec2 centre = vec2(0.5) + 0.2 * (vec2(water_hash(key), water_hash(key + 5.1)) - 0.5);
		vec2 away = (fract(q) - centre) * CELL;
		float r = max(length(away), 1e-4);
		float age = fract(clock) * period;
		float front = r - SPEED * age;
		float packet = exp(-front * front / 0.0005) * exp(-5.0 * age) * smoothstep(0.2, 0.14, r);
		slope += away / r * (-water_rain.y * K * sin(K * front) * packet);
	}
	return slope;
}

// The wave field's slope at p, averaged over a pixel (or grid cell) whose edges are dx and dy, and the variance of the
// slope that the averaging removed. Each wave is damped by how much of its phase one pixel spans (the Gaussian that
// matches a box filter), so distant water trades ripples for roughness and does not shimmer.
vec2 water_slope(vec2 p, vec2 dx, vec2 dy, out float lost_variance) {
	vec2 slope = vec2(0.0);
	lost_variance = 0.0;
	float patchy = 1.0;
	if (water_patches.x > 0.0) {
		patchy += water_patches.x * (2.0 * water_noise((p - water_patches.zw) / water_patches.y) - 1.0);
	}
	for (int i = 0; i < WATER_WAVES; i++) {
		vec4 wave = water_waves[i];
		float across = dot(wave.xy, dx);
		float down = dot(wave.xy, dy);
		float keep = exp(-(across * across + down * down) / 14.0);
		vec2 peak = wave.xy * (wave.z * patchy);
		slope += peak * (keep * cos(dot(wave.xy, p) + wave.w));
		lost_variance += 0.5 * dot(peak, peak) * (1.0 - keep * keep);
	}
	return slope + water_rain_slope(p);
}

// Unpolarised reflectance of a smooth air-to-water boundary (Fresnel's equations, not Schlick's fit).
float water_fresnel(float cos_air) {
	float c = clamp(cos_air, 0.0, 1.0);
	float g = sqrt(WATER_IOR * WATER_IOR - 1.0 + c * c);
	float s = (c - g) / (c + g);
	float p = (c * (g + c) - 1.0) / (c * (g - c) + 1.0);
	return 0.5 * s * s * (1.0 + p * p);
}

// Diffuse reflectance of the water itself for light entering from above: single scattering integrated along the
// refracted view ray down to the bottom, with Hapke's H functions for the light scattered more than once.
// `mu_view` and `mu_light` are the cosines of the two paths under water, `path` the view path's length.
vec3 water_scatter_albedo(vec3 absorption, vec3 scattering, float path, float mu_view, float mu_light) {
	vec3 extinction = max(absorption + scattering, vec3(1e-5));
	vec3 omega = scattering / extinction;
	vec3 gamma = sqrt(1.0 - omega);
	vec3 multiple = (1.0 + 2.0 * mu_light) / (1.0 + 2.0 * mu_light * gamma)
			* (1.0 + 2.0 * mu_view) / (1.0 + 2.0 * mu_view * gamma);
	vec3 reached = 1.0 - exp(-extinction * path * (1.0 + mu_view / mu_light));
	return 0.25 * omega * reached * mix(vec3(1.0), multiple, reached) / (mu_view + mu_light);
}
