#[compute]
#version 450
// The clear sky all round the eye, at the four wavelengths, over sky_uv(). Below the horizon: the hazy ground.

// air.glslinc 24f96049c831
#include "air.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D transmittance;
layout(set = 0, binding = 2) uniform sampler2D multiple;
layout(set = 0, binding = 3, rgba16f) uniform restrict writeonly image2D result;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec2 unit = vec2(at) / vec2(size - 1);
	float azimuth = unit.x * PI;
	float v = unit.y * 2.0 - 1.0;
	float height = p.air.w;
	float elevation = clamp(horizon_elevation(height) + sign(v) * v * v * 0.5 * PI, -0.5 * PI, 0.5 * PI);
	float mu = sin(elevation);
	float nu = mu * p.sun.y + cos(elevation) * sqrt(max(1.0 - p.sun.y * p.sun.y, 0.0)) * cos(azimuth);
	city_ahead = cos(elevation) * cos(azimuth); // the city's own table is laid out from the city, not from a lamp
	float ground = v < 0.0 ? to_ground(height, mu) : -1.0;
	float end = ground >= 0.0 ? ground : to_shell(height, mu, TOP - GROUND);
	vec4 light = vec4(0.0);
	vec4 through = vec4(1.0);
	march_air(transmittance, multiple, height, mu, nu, 0.0, end, 48, false, light, through);
	if (ground >= 0.0) {
		float cosine = ((GROUND + height) * p.sun.y + ground * nu) / GROUND;
		vec4 lit = sun_through(transmittance, 0.0, cosine) * max(cosine, 0.0) +
				PI * textureLod(multiple, multiple_uv(0.0, cosine, vec2(textureSize(multiple, 0))), 0.0);
		light += through * lit * p.air.z / PI;
	}
	imageStore(result, at, light * p.solar);
}
