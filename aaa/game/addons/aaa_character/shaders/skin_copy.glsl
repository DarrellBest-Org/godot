#[compute]
#version 450
// Copies the frame's diffuse light so the scatter pass can read it while it writes the frame.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D target;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (all(lessThan(cell, imageSize(target)))) {
		imageStore(target, cell, texelFetch(source, cell, 0));
	}
}
