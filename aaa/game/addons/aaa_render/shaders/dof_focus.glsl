#[versions]

single = "";
msaa = "#define MSAA";

#[compute]
#version 450
#VERSION_DEFINES
// Depth of field, pass 1 (one invocation): the lens. Writes 1 / focus distance and the blur radius of a point at
// infinity, in pixels. With autofocus the distance is the median of a patch of the depth buffer (a wire or a gap
// in the patch does not pull it) and moves there over time in dioptres, as a focus ring does.

#include "dof.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#ifdef MSAA
layout(set = 0, binding = 0) uniform sampler2DMS scene_depth;
#else
layout(set = 0, binding = 0) uniform sampler2D scene_depth;
#endif
// x = 1 / focus distance, y = radius at infinity, z = time, w = 1 once written
layout(rgba32f, set = 0, binding = 1) uniform restrict image2D lens;

layout(push_constant, std430) uniform Params {
	vec4 unproject;
	vec2 size;
	vec2 point; // where autofocus looks, in UV
	float inverse_focus; // the asked focus, 1 / metres
	float image_distance; // lens to sensor in metres (0: use focal_length)
	float focal_length; // metres
	float f_stop;
	float sensor_height; // metres
	float strength;
	float time; // seconds
	float smoothing; // time constant of the focus pull, in seconds
	int autofocus;
	int snap; // jump to the new focus
	float patch_size; // side of autofocus's patch, as a share of the frame's height
	float pad;
} params;

const int SIDE = 5;
const float FARTHEST = 0.0001; // 1 / metres

float metered() {
	float seen[SIDE * SIDE];
	for (int i = 0; i < SIDE * SIDE; i++) {
		vec2 offset = (vec2(i % SIDE, i / SIDE) / float(SIDE - 1) - 0.5) * params.patch_size * params.size.y;
		ivec2 at = ivec2(clamp(params.point * params.size + offset, vec2(0.0), params.size - 1.0));
		float value = inverse_distance(texelFetch(scene_depth, at, 0).r, params.unproject);
		int j = i;
		for (; j > 0 && seen[j - 1] > value; j--) {
			seen[j] = seen[j - 1];
		}
		seen[j] = value;
	}
	return seen[SIDE * SIDE / 2];
}

void main() {
	if (gl_GlobalInvocationID.xy != uvec2(0)) {
		return;
	}
	float focus = params.inverse_focus;
	if (params.autofocus != 0) {
		focus = max(metered(), FARTHEST);
		vec4 last = imageLoad(lens, ivec2(0));
		float elapsed = params.time - last.z;
		if (last.w == 1.0 && params.snap == 0 && params.smoothing > 0.0 && elapsed >= 0.0) {
			focus = mix(last.x, focus, 1.0 - exp(-elapsed / params.smoothing));
		}
	}
	// 1 / f = 1 / subject + 1 / image: the camera's field of view fixes the image distance, or the focal length is
	// given and the image distance follows.
	float focal = params.focal_length;
	float image = params.image_distance;
	if (focal > 0.0) {
		focus = min(focus, 0.95 / focal); // a lens cannot focus closer than its focal length
		image = 1.0 / (1.0 / focal - focus);
	} else {
		focal = 1.0 / (1.0 / image + focus);
	}
	float aperture = focal / params.f_stop;
	float radius = 0.5 * aperture * image * focus / params.sensor_height * params.size.y * params.strength;
	imageStore(lens, ivec2(0), vec4(focus, radius, params.time, 1.0));
}
