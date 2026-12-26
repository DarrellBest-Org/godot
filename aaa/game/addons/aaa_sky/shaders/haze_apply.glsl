#[compute]
#version 450
// Puts the air in front of the frame: colour = colour * kept + added, by distance.

// air.glslinc 24f96049c831
#include "air.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 4, rgba16f) uniform restrict image2D colour;
layout(set = 0, binding = 1) uniform sampler2D depth_buffer;
layout(set = 0, binding = 2) uniform sampler3D added;
layout(set = 0, binding = 3) uniform sampler3D kept;
layout(set = 0, binding = 5) uniform sampler2D sky_shafts;
layout(push_constant, std430) uniform Push {
	mat4 unproject; // from the screen and its depth to the camera's space
	vec4 frame; // width, height, range in km, km per unit of the world
	vec4 lamp; // toward the lamp that clouds shade, in the camera's space; 1 when there are such shadows
	vec4 fog; // how much of the light the engine's own distance fog takes per unit of the world; the rest unused
}
push;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = ivec2(push.frame.xy);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	float depth = texelFetch(depth_buffer, at, 0).x;
	vec2 uv = (vec2(at) + 0.5) / vec2(size);
	vec3 grid = vec3(textureSize(added, 0));
	vec4 value = imageLoad(colour, at);
	vec4 view = push.unproject * vec4(uv * 2.0 - 1.0, max(depth, 1e-7), 1.0);
	view.xyz /= view.w;
	if (depth <= 0.0) {
		// Sky: it carries its own air, evenly lit. Only the clouds' shadows in it are missing.
		if (push.lamp.w > 0.0) {
			vec3 shafts = textureLod(sky_shafts, uv, 0.0).rgb;
			shafts *= aerosol_phase(dot(normalize(view.xyz), push.lamp.xyz));
			imageStore(colour, at, vec4(max(value.rgb + shafts, vec3(0.0)), value.a));
		}
		return;
	}
	float away = length(view.xyz);
	// What fog hides, the air in it hides no more: of a thing deep in fog we see fog, on average this far away. Hazed by
	// its own distance, far fog would end in the light of clear air, paler than the clouds behind it.
	if (push.fog.x * away > 1e-4) {
		away = (1.0 - exp(-push.fog.x * away)) / push.fog.x;
	}
	away *= push.frame.w;
	vec3 at_grid = (vec3(uv, sqrt(clamp(away / push.frame.z, 0.0, 1.0))) * (grid - 1.0) + 0.5) / grid;
	value.rgb = value.rgb * textureLod(kept, at_grid, 0.0).rgb + textureLod(added, at_grid, 0.0).rgb;
	imageStore(colour, at, value);
}
