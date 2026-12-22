#[compute]

#version 460

#VERSION_DEFINES

#extension GL_EXT_ray_query : require

// Ray tracing debug view: one primary ray per pixel through the scenario's TLAS, lit by the sun with a ray-traced
// shadow and a flat sky/ground ambient. It shows exactly what later ray traced passes (reflections, shadows, GI) see,
// so it can be compared against the raster frame from the same camera.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#define RT_SCENE_SET 0
#include "ray_tracing_scene_inc.glsl"

layout(rgba16f, set = 1, binding = 0) uniform restrict writeonly image2D output_image;

layout(set = 1, binding = 1, std140) uniform Params {
	mat4 inv_projection;
	mat4 cam_to_world;

	vec4 sun_direction; // xyz: towards the sun, w: 1.0 if there is a sun.
	vec4 sun_color; // rgb * energy.
	vec4 sky_color; // rgb * energy, w: exposure.
	vec4 ground_color;

	ivec2 size;
	uint cull_mask;
	uint mode;

	uint orthogonal;
	uint pad0;
	uint pad1;
	uint pad2;
}
params;

#define MODE_LIT 0u
#define MODE_ALBEDO 1u
#define MODE_NORMAL 2u
#define MODE_INSTANCE 3u

vec3 linear_to_srgb(vec3 color) {
	color = clamp(color, vec3(0.0), vec3(1.0));
	const vec3 a = vec3(0.055f);
	return mix((vec3(1.0f) + a) * pow(color.rgb, vec3(1.0f / 2.4f)) - a, 12.92f * color.rgb, lessThan(color.rgb, vec3(0.0031308f)));
}

vec3 hash_color(uint p_value) {
	uint h = p_value * 747796405u + 2891336453u;
	h = ((h >> ((h >> 28u) + 4u)) ^ h) * 277803737u;
	h = (h >> 22u) ^ h;
	return vec3(float(h & 255u), float((h >> 8u) & 255u), float((h >> 16u) & 255u)) / 255.0;
}

vec3 sky(vec3 p_dir) {
	return mix(params.ground_color.rgb, params.sky_color.rgb, smoothstep(-0.2, 0.2, p_dir.y));
}

void main() {
	ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pos, params.size))) {
		return;
	}

	vec2 ndc = (vec2(pos) + 0.5) / vec2(params.size) * 2.0 - 1.0;
	ndc.y = -ndc.y; // Image rows go down, clip space Y goes up.
	vec4 view = params.inv_projection * vec4(ndc, 1.0, 1.0);
	view.xyz /= view.w;
	vec3 origin = params.cam_to_world[3].xyz;
	vec3 dir = normalize(mat3(params.cam_to_world) * view.xyz);
	if (params.orthogonal != 0u) {
		// Orthogonal camera: parallel rays from the near plane.
		vec4 near_view = params.inv_projection * vec4(ndc, 0.0, 1.0);
		origin = (params.cam_to_world * vec4(near_view.xyz / near_view.w, 1.0)).xyz;
		dir = normalize(mat3(params.cam_to_world) * vec3(0.0, 0.0, -1.0));
	}

	rayQueryEXT rq;
	rayQueryInitializeEXT(rq, rt_tlas, gl_RayFlagsOpaqueEXT, params.cull_mask, origin, 0.0, dir, 1e6);
	while (rayQueryProceedEXT(rq)) {
	}

	vec3 color;
	if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
		uint instance = uint(rayQueryGetIntersectionInstanceIdEXT(rq, true));
		RTSurface s = rt_surface_from_hit(
				instance,
				uint(rayQueryGetIntersectionPrimitiveIndexEXT(rq, true)),
				rayQueryGetIntersectionBarycentricsEXT(rq, true),
				rayQueryGetIntersectionObjectToWorldEXT(rq, true),
				origin, dir, rayQueryGetIntersectionTEXT(rq, true));

		if (params.mode == MODE_ALBEDO) {
			color = s.albedo;
		} else if (params.mode == MODE_NORMAL) {
			color = s.normal * 0.5 + 0.5;
		} else if (params.mode == MODE_INSTANCE) {
			color = hash_color(instance);
		} else {
			vec3 light = sky(s.normal) * (0.5 + 0.5 * s.normal.y);
			if (params.sun_direction.w > 0.0) {
				float n_dot_l = dot(s.normal, params.sun_direction.xyz);
				if (n_dot_l > 0.0) {
					// Shadow ray, offset along the geometric normal to leave the surface.
					rayQueryEXT shadow;
					rayQueryInitializeEXT(shadow, rt_tlas, gl_RayFlagsOpaqueEXT | gl_RayFlagsTerminateOnFirstHitEXT, RT_MASK_SHADOW_CASTER, s.position + s.geometric_normal * 0.01, 0.0, params.sun_direction.xyz, 1e5);
					while (rayQueryProceedEXT(shadow)) {
					}
					if (rayQueryGetIntersectionTypeEXT(shadow, true) == gl_RayQueryCommittedIntersectionNoneEXT) {
						light += params.sun_color.rgb * n_dot_l;
					}
				}
			}
			color = s.albedo * light + s.emission;
		}
	} else {
		color = params.mode == MODE_LIT ? sky(dir) : vec3(0.0);
	}

	if (params.mode == MODE_LIT) {
		color *= params.sky_color.w;
		color = color / (1.0 + color); // Reinhard: a debug view, not the game's tonemapper.
	}
	imageStore(output_image, pos, vec4(linear_to_srgb(color), 1.0));
}
