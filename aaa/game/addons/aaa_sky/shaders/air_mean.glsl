#[compute]
#version 450
// The mean of the air's cloud shadow map, in one texel: what shafts are brighter or darker than.

layout(local_size_x = 1, local_size_y = 1) in;
layout(set = 0, binding = 1) uniform sampler2D air;
layout(set = 0, binding = 2, rgba16f) uniform restrict writeonly image2D result;

const int SIDE = 64;

void main() {
	vec4 sum = vec4(0.0);
	for (int i = 0; i < SIDE * SIDE; i++) {
		sum += textureLod(air, (vec2(i % SIDE, i / SIDE) + 0.5) / float(SIDE), 0.0);
	}
	imageStore(result, ivec2(0), sum / float(SIDE * SIDE));
}
