#[vertex]

#version 450

#VERSION_DEFINES

void main() {
	vec2 base_arr[3] = vec2[](vec2(-1.0, -1.0), vec2(-1.0, 3.0), vec2(3.0, -1.0));
	gl_Position = vec4(base_arr[gl_VertexIndex], 0.0, 1.0);
}

#[fragment]

#version 450

#VERSION_DEFINES

#ifdef MODE_MSAA
layout(set = 0, binding = 0) uniform sampler2DMS source_depth;
#else
layout(set = 0, binding = 0) uniform sampler2D source_depth;
#endif

layout(push_constant, std430) uniform Params {
	vec2 scale; // Size of a pixel of the pass in pixels of the view.
	vec2 offset; // How far the pass moves the picture, in its own pixels.
	ivec2 last_pixel;
	uvec2 pad;
}
params;

void main() {
	ivec2 center = ivec2((gl_FragCoord.xy - params.offset) * params.scale);
	// The farthest depth around the point that the pass looks at. The view has its own jitter, and surfaces that are seen
	// at a grazing angle change their depth a lot from one pixel to the next.
	float depth = 1.0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			// The third argument is the sample or the mip.
			depth = min(depth, texelFetch(source_depth, clamp(center + ivec2(x, y), ivec2(0), params.last_pixel), 0).r);
		}
	}
	// Room for rounding, where the surface faces the camera.
	gl_FragDepth = depth * 0.999;
}
