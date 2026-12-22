#[compute]
#version 450
// Puts the air in front of the frame: colour = colour * kept + added, by distance.

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 0, rgba16f) uniform restrict image2D colour;
layout(set = 0, binding = 1) uniform sampler2D depth_buffer;
layout(set = 0, binding = 2) uniform sampler3D added;
layout(set = 0, binding = 3) uniform sampler3D kept;
layout(push_constant, std430) uniform Push {
	mat4 unproject; // from the screen and its depth to the camera's space
	vec4 frame; // width, height, range in km, km per unit of the world
}
push;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = ivec2(push.frame.xy);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	float depth = texelFetch(depth_buffer, at, 0).x;
	if (depth <= 0.0) {
		return; // sky: it carries its own air
	}
	vec2 uv = (vec2(at) + 0.5) / vec2(size);
	vec4 view = push.unproject * vec4(uv * 2.0 - 1.0, depth, 1.0);
	float away = length(view.xyz / view.w) * push.frame.w;
	vec3 grid = vec3(textureSize(added, 0));
	vec3 at_grid = (vec3(uv, sqrt(clamp(away / push.frame.z, 0.0, 1.0))) * (grid - 1.0) + 0.5) / grid;
	vec4 value = imageLoad(colour, at);
	value.rgb = value.rgb * textureLod(kept, at_grid, 0.0).rgb + textureLod(added, at_grid, 0.0).rgb;
	imageStore(colour, at, value);
}
