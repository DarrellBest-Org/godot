#[versions]

single = "";
msaa = "#define MSAA";

#[compute]
#version 450
#VERSION_DEFINES
// Motion blur, pass 1: a copy of the frame for the gather to read and, beside it, each pixel's smear (how far it
// travels while the shutter is open, each way from where it is drawn, in pixels) and its distance from the camera.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D scene_color;
// Under MSAA the resolved buffers mix the two surfaces of an edge pixel into a vector neither has: one sample's own
// vector and depth are read instead.
#ifdef MSAA
#define SCENE_SAMPLER sampler2DMS
#else
#define SCENE_SAMPLER sampler2D
#endif
layout(set = 0, binding = 1) uniform SCENE_SAMPLER scene_velocity; // last frame's screen position minus this one's, in UV
layout(set = 0, binding = 2) uniform SCENE_SAMPLER scene_depth; // reversed: 1 near, 0 far
layout(rgba16f, set = 0, binding = 3) uniform restrict writeonly image2D copy;
layout(rgba16f, set = 0, binding = 4) uniform restrict writeonly image2D smear; // xy pixels, z metres

layout(push_constant, std430) uniform Params {
	mat4 reprojection; // this frame's clip space to last frame's
	vec4 unproject; // distance = (x * depth + y) / (z * depth + w)
	vec2 size;
	float reach; // the smear each way, as a share of a frame's travel
	float max_pixels;
	float camera_amount;
	float object_amount;
	vec2 pad;
} params;

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (pixel.x >= int(params.size.x) || pixel.y >= int(params.size.y)) {
		return;
	}
	vec4 color = texelFetch(scene_color, pixel, 0);
	// One broken pixel must not smear into a broken streak.
	color = mix(clamp(color, vec4(0.0), vec4(60000.0)), vec4(0.0), isnan(color));
	imageStore(copy, pixel, color);

	float depth = texelFetch(scene_depth, pixel, 0).r;
	vec2 velocity = texelFetch(scene_velocity, pixel, 0).xy;
	vec2 uv = (vec2(pixel) + 0.5) / params.size;
	// Godot writes no vector for the sky, nor, under FSR 2, for anything that did not itself move.
	bool unwritten = depth <= 0.0 || all(lessThanEqual(velocity, vec2(-1.0)));
	bool split = params.camera_amount != 1.0 || params.object_amount != 1.0;
	if (unwritten || split) {
		vec4 last = params.reprojection * vec4(uv * 2.0 - 1.0, depth, 1.0);
		vec2 camera = last.w > 1e-6 ? last.xy / last.w * 0.5 + 0.5 - uv : vec2(0.0);
		if (unwritten) {
			velocity = camera;
		}
		if (split) {
			float whole = length(velocity);
			velocity = camera * params.camera_amount + (velocity - camera) * params.object_amount;
			// Something held to the camera moves against the camera's own motion and stands still on screen: taking
			// one of the two away must never blur a pixel more than it moves.
			velocity *= min(1.0, whole / max(length(velocity), 1e-9));
		}
	}
	vec2 travel = velocity * params.size * params.reach;
	float pixels = length(travel);
	if (!(pixels < 1e6)) {
		travel = vec2(0.0);
	} else if (pixels > params.max_pixels) {
		travel *= params.max_pixels / pixels;
	}
	float metres = (params.unproject.x * depth + params.unproject.y) / (params.unproject.z * depth + params.unproject.w);
	metres = depth <= 0.0 ? 60000.0 : clamp(abs(metres), 0.0, 60000.0);
	imageStore(smear, pixel, vec4(travel, metres, 0.0));
}
