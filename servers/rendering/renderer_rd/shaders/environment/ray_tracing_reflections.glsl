#[compute]

#version 460

#VERSION_DEFINES

#extension GL_EXT_ray_query : require
#extension GL_EXT_nonuniform_qualifier : require

// Ray traced reflections (R6, R7 step 2), hybrid with screen space reflections like Lumen: SSR has already traced
// every pixel against the depth buffer and found what is on screen. This pass traces the remainder (whatever SSR
// did not fully cover) against the scene's TLAS, shades the hit with rt_shade_surface and blends it under the SSR
// result in the SSR buffer. The SSR roughness filter and resolve that follow blur it by roughness, and the scene
// shader applies it as it applies SSR. Rays that hit nothing are left to the sky and reflection probes.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#define RT_SCENE_SET 0
#include "ray_tracing_scene_inc.glsl"

layout(set = 1, binding = 0) uniform sampler2D source_depth; // The SSR buffer's resolution (half or full).
layout(set = 1, binding = 1) uniform sampler2D source_normal_roughness;
layout(rgba16f, set = 1, binding = 2) uniform restrict image2D ssr_image;

layout(r8, set = 1, binding = 4) uniform restrict writeonly image2D mip_level_image;

layout(set = 1, binding = 3, std140) uniform Params {
	mat4 inv_projection; // Depth-corrected, as the SSR pass uses it.
	mat4 cam_to_world;
	vec4 eye_offset;

	ivec2 size;
	uint cull_mask;
	uint orthogonal;

	float max_distance;
	float mipmaps;
	vec2 projection_scale; // Clip units per view unit at distance 1.
}
params;

vec3 compute_view_pos(vec2 p_uv, float p_depth) {
	vec4 pos = params.inv_projection * vec4(p_uv * 2.0 - 1.0, p_depth, 1.0);
	return pos.xyz / pos.w;
}

// The roughness blur of a hit as an SSR mip level. Same cone fit as the SSR pass, but from the real ray length: SSR
// only knows how far its ray ran on screen, which says nothing about a hit it never found.
float reflection_mip_level(float p_roughness, float p_view_distance, float p_ray_length) {
	if (p_roughness <= 0.001) {
		return 0.0;
	}
	// Length of the reflected ray on screen, seen from the camera through the mirror (fraction of the screen).
	float seen_from = params.orthogonal != 0u ? 1.0 : p_view_distance + p_ray_length;
	float len = p_ray_length / max(seen_from, 0.0001) * max(params.projection_scale.x, params.projection_scale.y) * 0.5;
	float opposite = 2.0 * tan(min(p_roughness, 0.999) * 3.14159265359 * 0.5) * len;
	float radius = opposite * (sqrt(opposite * opposite + 4.0 * len * len) - opposite) / max(4.0 * len, 0.000001);
	return clamp(log2(radius * float(max(params.size.x, params.size.y)) / 16.0 + 1.0), 0.0, params.mipmaps - 1.0);
}

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}

	float depth = texelFetch(source_depth, pixel, 0).x;
	if (depth == 0.0) {
		return; // Sky.
	}

	// Same roughness decode and cutoff as the SSR pass, so both cover the same pixels.
	vec4 normal_roughness = texelFetch(source_normal_roughness, pixel, 0);
	float roughness = normal_roughness.w;
	if (roughness > 0.5) {
		roughness = 1.0 - roughness;
	}
	roughness /= (127.0 / 255.0);
	if (roughness >= 0.7) {
		return;
	}

	vec4 ssr = imageLoad(ssr_image, pixel);
	if (ssr.a >= 0.999) {
		return; // SSR found it on screen; that result has the full lighting of the frame.
	}

	vec2 uv = (vec2(pixel) + 0.5) / vec2(params.size);
	vec3 view_pos = compute_view_pos(uv, depth);
	vec3 view_normal = normalize(normal_roughness.xyz * 2.0 - 1.0);
	vec3 view_dir = params.orthogonal != 0u ? vec3(0.0, 0.0, -1.0) : normalize(view_pos + params.eye_offset.xyz);
	vec3 view_ray = reflect(view_dir, view_normal);
	if (dot(view_ray, view_normal) < 0.0) {
		view_ray = normalize(view_ray - view_normal * 2.0 * dot(view_ray, view_normal));
	}

	mat3 cam_basis = mat3(params.cam_to_world);
	vec3 world_pos = (params.cam_to_world * vec4(view_pos, 1.0)).xyz;
	vec3 world_normal = normalize(cam_basis * view_normal);
	vec3 world_ray = normalize(cam_basis * view_ray);

	// Leave the surface: depth buffer positions are only as exact as the depth, so the bias grows with distance.
	float bias = 0.01 + 0.002 * length(view_pos);
	vec3 origin = world_pos + world_normal * bias;

	RTHit hit;
	if (!rt_trace(origin, world_ray, params.max_distance, params.cull_mask, hit)) {
		return; // A miss: the sky and reflection probes already hold the right answer.
	}

	RTSurface s = rt_surface_from_hit(hit, origin, world_ray);
	vec3 color = rt_shade_surface(s, hit.instance);

	// The SSR buffer holds colours tone mapped by luminance (resolved by the scene shader), premultiplied by coverage.
	const vec3 rec709_luminance_weights = vec3(0.2126, 0.7152, 0.0722);
	color /= 1.0 + dot(color, rec709_luminance_weights);
	if (ssr.a < 0.5) {
		imageStore(mip_level_image, pixel, vec4(reflection_mip_level(roughness, length(view_pos), hit.t) / 14.0));
	}
	imageStore(ssr_image, pixel, vec4(ssr.rgb + color * (1.0 - ssr.a), 1.0));
}
