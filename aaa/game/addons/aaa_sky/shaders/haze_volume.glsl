#[compute]
#version 450
// The air between the camera and everything in view, on a coarse grid through the frustum: light added (layer 0 of
// the pair) and share of the light behind that is left. Slice k is at (k / last)^2 of the range.

// air.glslinc 93e063be2dd7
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
	vec4 eye; // height in km, 1 to add a second lamp to what the first left
}
push;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec3 size = imageSize(added);
	if (any(greaterThanEqual(at, size.xy))) {
		return;
	}
	vec2 unit = vec2(at) / vec2(size.xy - 1);
	vec3 eye = normalize(push.corner.xyz + push.across.xyz * unit.x + push.down.xyz * unit.y);
	float height = max(push.eye.x, 0.001);
	float nu = dot(eye, p.sun.xyz);
	vec4 light = vec4(0.0);
	vec4 through = vec4(1.0);
	float from = 0.0;
	for (int k = 0; k < size.z; k++) {
		float share = float(k) / float(size.z - 1);
		float to = share * share * push.down.w;
		if (k > 0) {
			march_air(transmittance, multiple, height, eye.y, nu, from, to, 2, true, light, through);
		}
		vec3 before = push.eye.y > 0.0 ? imageLoad(added, ivec3(at, k)).rgb : vec3(0.0);
		imageStore(added, ivec3(at, k), vec4(before + max(to_rgb(light * p.solar), vec3(0.0)), 0.0));
		// What is left of the light behind is the same for every lamp.
		if (push.eye.y == 0.0) {
			imageStore(kept, ivec3(at, k), vec4(share_to_rgb(through), 0.0));
		}
		from = to;
	}
}
