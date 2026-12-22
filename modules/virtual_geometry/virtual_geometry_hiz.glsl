#[versions]

first = "#define MODE_FIRST";
first_msaa = "#define MODE_FIRST\n#define MSAA";
reduce = "";

#[compute]

#version 450

#VERSION_DEFINES

// Depth pyramid for occlusion tests: each texel holds the farthest depth of the
// pixels it covers (reversed Z: the smallest value). Mip 0 is a power of two in
// size, so each of its texels covers up to 3x3 pixels and later mips are exact.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#ifdef MSAA
layout(set = 0, binding = 0) uniform sampler2DMS source;
#else
layout(set = 0, binding = 0) uniform sampler2D source;
#endif
layout(r32f, set = 0, binding = 1) uniform restrict writeonly image2D dest;

layout(push_constant, std430) uniform Params {
	ivec2 source_size;
	ivec2 dest_size;
	int sample_count;
	int pad0;
	int pad1;
	int pad2;
}
params;

void main() {
	ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pos, params.dest_size))) {
		return;
	}
#ifdef MODE_FIRST
	ivec2 from = (pos * params.source_size) / params.dest_size;
	ivec2 to = ((pos + 1) * params.source_size + params.dest_size - 1) / params.dest_size;
#else
	ivec2 from = pos * 2;
	ivec2 to = from + 2;
#endif
	to = min(to, params.source_size);
	float farthest = 1.0;
	for (int y = from.y; y < to.y; y++) {
		for (int x = from.x; x < to.x; x++) {
#ifdef MSAA
			for (int i = 0; i < params.sample_count; i++) {
				farthest = min(farthest, texelFetch(source, ivec2(x, y), i).x);
			}
#else
			farthest = min(farthest, texelFetch(source, ivec2(x, y), 0).x);
#endif
		}
	}
	imageStore(dest, pos, vec4(farthest));
}
