#[compute]
#version 450
// The air between the camera and everything in view, on a coarse grid through the frustum: light added (layer 0 of
// the pair) and share of the light behind that is left. Slice k is at (k / last)^2 of the range. One more slice of
// `added` holds what the cloud shadows changed on the whole way, for the sky, which carries evenly lit air of its own;
// divided by the haze's phase, whose peak round the sun is narrower than a cell.

// air.glslinc 24f96049c831
#include "air.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D transmittance;
layout(set = 0, binding = 2) uniform sampler2D multiple;
layout(set = 0, binding = 3, rgba16f) uniform restrict image3D added;
layout(set = 0, binding = 4, rgba16f) uniform restrict writeonly image3D kept;
layout(push_constant, std430) uniform Push {
	vec4 corner; // view ray (world, unit length along the view axis) at the top left
	vec4 across; // to the top right
	vec4 down; // to the bottom left; w is the range in km
	vec4 eye; // height in km, 1 to add a second lamp to what the first left, km per unit, 1 when clouds shade this lamp
	vec4 shade; // the cloud shadow map: centre (x, z) from the eye and side, all in km
}
push;
layout(set = 0, binding = 5) uniform sampler2D cloud_shadow;

// Four places in a slice of a cell, at eighths and thirds of it: a fixed pattern, since the map is finer than the grid.
const vec3 PLACES[4] = vec3[](vec3(-0.125, -0.375, 0.125), vec3(0.375, -0.125, 0.375), vec3(-0.375, 0.125, 0.625),
		vec3(0.125, 0.375, 0.875));

// How much more or less of the lamp's light reaches the air between `from` and `to` than the even share that air and
// sky are lit with. Beyond the map: nothing, for its mean at a low sun is of clouds without end, and dusk has an end.
float shaft(vec3 eye, vec3 right, vec3 below, float from, float to) {
	float sum = 0.0;
	for (int i = 0; i < 4; i++) {
		float t = mix(from, to, PLACES[i].z);
		vec3 at = (eye + right * PLACES[i].x + below * PLACES[i].y) * t;
		// The map is of sea level: higher up, the same ray to the lamp meets it farther on the lamp's far side.
		float up = push.eye.x + at.y;
		vec2 place = (at.xz - p.sun.xz / max(p.sun.y, 0.02) * up - push.shade.xy) / push.shade.z;
		float edge = 1.0 - smoothstep(0.35, 0.5, max(abs(place.x), abs(place.y)));
		float below_clouds = clamp(1.0 - 4.0 * (up - p.clouds.x) / p.clouds.y, 0.0, 1.0);
		float above_ground = smoothstep(-0.05, 0.0, up);
		sum += above_ground * (textureLod(cloud_shadow, place + 0.5, 0.0).r - p.sun.w) * edge * below_clouds;
	}
	return 0.25 * sum * smoothstep(0.0, 0.06, p.sun.y);
}

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec3 size = imageSize(added) - ivec3(0, 0, 1);
	if (any(greaterThanEqual(at, size.xy))) {
		return;
	}
	vec2 unit = vec2(at) / vec2(size.xy - 1);
	vec3 eye = push.corner.xyz + push.across.xyz * unit.x + push.down.xyz * unit.y;
	float stretch = 1.0 / length(eye);
	eye *= stretch;
	vec3 right = push.across.xyz * stretch / float(size.x - 1);
	vec3 below = push.down.xyz * stretch / float(size.y - 1);
	float height = max(push.eye.x, 0.001);
	float nu = dot(eye, p.sun.xyz);
	city_ahead = toward_city(eye);
	vec4 light = vec4(0.0);
	vec4 through = vec4(1.0);
	vec4 shafts = vec4(0.0);
	float from = 0.0;
	for (int k = 0; k < size.z; k++) {
		float share = float(k) / float(size.z - 1);
		float to = share * share * push.down.w;
		if (k > 0) {
			if (push.eye.w > 0.0) {
				float t = 0.5 * (from + to);
				float here = max(height_at(height, eye.y, t), 0.0);
				vec3 density = density_at(here);
				vec4 loss = max(loss_at(density), vec4(1e-9));
				vec4 source = p.rayleigh * density.x * rayleigh_phase(nu) + p.aerosol * density.y * aerosol_phase(nu);
				source *= sun_through(transmittance, here, ((GROUND + height) * p.sun.y + t * nu) / (GROUND + here));
				source *= shaft(eye, right, below, from, to);
				shafts += through * source * (1.0 - exp(-loss * (to - from))) / loss;
			}
			march_air(transmittance, multiple, height, eye.y, nu, from, to, 2, true, light, through);
		}
		vec3 before = push.eye.y > 0.0 ? imageLoad(added, ivec3(at, k)).rgb : vec3(0.0);
		// Their fourth numbers are for haze_material.gdshaderinc: the range, and the size of a unit.
		imageStore(added, ivec3(at, k), vec4(before + max(to_rgb((light + shafts) * p.solar), vec3(0.0)), push.down.w));
		// What is left of the light behind is the same for every lamp.
		if (push.eye.y == 0.0) {
			imageStore(kept, ivec3(at, k), vec4(share_to_rgb(through), push.eye.z));
		}
		from = to;
	}
	vec3 before = push.eye.y > 0.0 ? imageLoad(added, ivec3(at, size.z)).rgb : vec3(0.0);
	imageStore(added, ivec3(at, size.z), vec4(before + to_rgb(shafts * p.solar) / aerosol_phase(nu), push.down.w));
}
