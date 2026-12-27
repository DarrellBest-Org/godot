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

float depth_at(ivec2 pixel) {
	// The third argument is the sample or the mip.
	return texelFetch(source_depth, clamp(pixel, ivec2(0), params.last_pixel), 0).r;
}

void main() {
	ivec2 center = ivec2((gl_FragCoord.xy - params.offset) * params.scale);
	float depth = depth_at(center);
	// The view has its own jitter and looks through the middle of its pixels, so the point that the pass looks at can be up to
	// a pixel away. Over a flat surface, depth changes evenly from pixel to pixel. At an edge, the smaller of the two steps is
	// the one along the surface, and what lies behind the edge stays hidden.
	vec2 before = abs(vec2(depth_at(center - ivec2(1, 0)), depth_at(center - ivec2(0, 1))) - depth);
	vec2 after = abs(vec2(depth_at(center + ivec2(1, 0)), depth_at(center + ivec2(0, 1))) - depth);
	vec2 slope = min(before, after);
	// Some more room for rounding. Too much would let through what is right behind the surface.
	gl_FragDepth = max((depth - slope.x - slope.y) * 0.9999, 0.0);
}
