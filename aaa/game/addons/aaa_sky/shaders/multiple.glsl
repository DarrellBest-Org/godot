#[compute]
#version 450
// Light that has scattered more than once (Hillaire 2020), over (sun height, height above ground).

// air.glslinc 24f96049c831
#include "air.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D transmittance;
layout(set = 0, binding = 2, rgba16f) uniform restrict writeonly image2D result;

const int RAYS = 64;
const int STEPS = 24;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec2 unit = vec2(at) / vec2(size - 1);
	float side = unit.x * 2.0 - 1.0;
	float sun_mu = side * abs(side);
	float height = max(unit.y * unit.y * (TOP - GROUND), 1e-3);
	float r = GROUND + height;
	vec4 light = vec4(0.0);
	vec4 feedback = vec4(0.0);
	for (int ray = 0; ray < RAYS; ray++) {
		float k = float(ray) + 0.5;
		float mu = 1.0 - 2.0 * k / float(RAYS);
		float nu = mu * sun_mu + sqrt(1.0 - mu * mu) * sqrt(1.0 - sun_mu * sun_mu) * cos(PI * (1.0 + sqrt(5.0)) * k);
		float ground = to_ground(height, mu);
		float end = ground >= 0.0 ? ground : to_shell(height, mu, TOP - GROUND);
		vec4 through = vec4(1.0);
		for (int i = 0; i < STEPS; i++) {
			float a = float(i) / float(STEPS);
			float b = float(i + 1) / float(STEPS);
			a *= a;
			b *= b;
			float t = end * 0.5 * (a + b);
			float here = max(height_at(height, mu, t), 0.0);
			vec3 density = density_at(here);
			vec4 loss = max(loss_at(density), vec4(1e-9));
			vec4 left = exp(-loss * end * (b - a));
			vec4 gain = (p.rayleigh * density.x + p.aerosol * density.y) * (1.0 - left) / loss * through;
			light += gain * sun_through(transmittance, here, (r * sun_mu + t * nu) / (GROUND + here)) / (4.0 * PI);
			feedback += gain;
			through *= left;
		}
		if (ground >= 0.0) {
			float cosine = (r * sun_mu + ground * nu) / GROUND;
			light += through * sun_through(transmittance, 0.0, cosine) * max(cosine, 0.0) * p.air.z / PI;
		}
	}
	imageStore(result, at, light / float(RAYS) / (1.0 - feedback / float(RAYS)));
}
