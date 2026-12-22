// Probe GI trace pass: its inputs, and how a probe ray is lit once it has hit something or left the scene.
// Shared by the two ways of finding the hit, the software BVH (probe_gi.glsl, MODE_TRACE) and ray queries on the
// scene's TLAS (probe_gi_trace_rt.glsl), so both light the probes the same way.
// Define PROBE_TRACE_SET (the descriptor set index) before including.

#include "probe_gi_inc.glsl"

#define SKY_MODE_NONE 0u
#define SKY_MODE_COLOR 1u
#define SKY_MODE_SKY 2u

struct Light {
	vec4 position_type; // w: 0 directional, 1 omni, 2 spot
	vec4 direction_range; // xyz: direction the light travels, w: range
	vec4 color_attenuation; // rgb: linear color * energy * indirect energy, w: distance attenuation exponent
	vec4 spot; // x: cos(spot angle), y: spot attenuation, z: casts shadows (0/1)
};

layout(set = PROBE_TRACE_SET, binding = 2, std430) restrict readonly buffer Lights {
	Light data[];
}
lights;

layout(set = PROBE_TRACE_SET, binding = 3, std140) uniform Volume {
	VolumeData data;
}
volume;

layout(rgba32f, set = PROBE_TRACE_SET, binding = 4) uniform restrict writeonly image2D ray_data;

layout(set = PROBE_TRACE_SET, binding = 5) uniform texture2D irradiance_atlas;
layout(set = PROBE_TRACE_SET, binding = 6) uniform texture2D depth_atlas;
layout(set = PROBE_TRACE_SET, binding = 7) uniform sampler linear_sampler;

#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = PROBE_TRACE_SET, binding = 8) uniform texture2DArray sky_radiance;
#else
layout(set = PROBE_TRACE_SET, binding = 8) uniform texture2D sky_radiance;
#endif
layout(set = PROBE_TRACE_SET, binding = 9) uniform sampler linear_sampler_mipmaps;
layout(set = PROBE_TRACE_SET, binding = 10) uniform texture2D probe_offsets;

// Whether anything lies between origin and origin + dir * max_t. Each trace path defines it for its own scene.
bool light_blocked(vec3 origin, vec3 dir, float max_t);

vec3 sky_light(vec3 dir) {
	VolumeData v = volume.data;
	if (v.sky_mode == SKY_MODE_COLOR) {
		return v.sky_color_or_orientation.rgb * v.sky_energy;
	} else if (v.sky_mode == SKY_MODE_SKY) {
		vec4 q = vec4(v.sky_color_or_orientation.xyz, v.sky_color_or_orientation.w * sqrt(max(0.0, 1.0 - dot(v.sky_color_or_orientation.xyz, v.sky_color_or_orientation.xyz))));
		vec3 sky_dir = cross(q.xyz, dir);
		sky_dir = dir + ((sky_dir * q.w) + cross(q.xyz, sky_dir)) * 2.0;
#ifdef USE_RADIANCE_OCTMAP_ARRAY
		vec3 c = textureLod(sampler2DArray(sky_radiance, linear_sampler_mipmaps), vec3(vec3_to_oct_with_border(sky_dir, v.sky_border_size), 0.0), 2.0).rgb;
#else
		vec3 c = textureLod(sampler2D(sky_radiance, linear_sampler_mipmaps), vec3_to_oct_with_border(sky_dir, v.sky_border_size), 2.0).rgb;
#endif
		return c * v.sky_energy;
	}
	return vec3(0.0);
}

float omni_attenuation(float distance, float inv_range, float decay) {
	float nd = distance * inv_range;
	nd *= nd;
	nd *= nd;
	nd = max(1.0 - nd, 0.0);
	nd *= nd;
	return nd * pow(max(distance, 0.0001), -decay);
}

vec3 direct_light(vec3 pos, vec3 normal, vec3 shadow_origin) {
	vec3 result = vec3(0.0);
	for (uint i = 0u; i < volume.data.light_count; i++) {
		Light l = lights.data[i];
		uint type = uint(l.position_type.w);
		vec3 to_light;
		float dist;
		float attenuation = 1.0;
		if (type == 0u) {
			to_light = -l.direction_range.xyz;
			dist = 1e5;
		} else {
			vec3 rel = l.position_type.xyz - pos;
			dist = length(rel);
			if (dist >= l.direction_range.w) {
				continue;
			}
			to_light = rel / max(dist, 1e-4);
			attenuation = omni_attenuation(dist, 1.0 / l.direction_range.w, l.color_attenuation.w);
			if (type == 2u) {
				float cutoff = l.spot.x;
				float scos = max(dot(-to_light, l.direction_range.xyz), cutoff);
				float rim = max(0.0001, (1.0 - scos) / (1.0 - cutoff));
				attenuation *= 1.0 - pow(rim, l.spot.y);
			}
		}
		float n_dot_l = dot(normal, to_light);
		if (n_dot_l <= 0.0 || attenuation <= 0.0) {
			continue;
		}
		if (l.spot.z > 0.5 && light_blocked(shadow_origin, to_light, dist - 0.02)) {
			continue;
		}
		result += l.color_attenuation.rgb * n_dot_l * attenuation;
	}
	return result;
}

// The ray of this invocation (x: ray, y: probe update slot). False if there is none.
bool probe_ray(out vec3 origin, out vec3 dir) {
	VolumeData v = volume.data;
	uint ray_index = gl_GlobalInvocationID.x;
	uint update_slot = gl_GlobalInvocationID.y;
	if (ray_index >= uint(v.rays_per_probe) || update_slot >= v.probe_update_count) {
		return false;
	}
	int probe_index = int((v.probe_offset + update_slot) % v.probe_count);
	ivec3 coord = probe_coord_from_index(probe_index, v.probe_counts);
	origin = probe_world_position(coord, v) + texelFetch(sampler2D(probe_offsets, linear_sampler), probe_tile(probe_index, v.probe_counts), 0).xyz;
	dir = probe_ray_direction(ray_index, v);
	return true;
}

// Ray results, as the blend and relocation passes read them: rgb = radiance, a = distance.
void store_ray(vec4 result) {
	imageStore(ray_data, ivec2(gl_GlobalInvocationID.xy), result);
}

void store_miss(vec3 dir) {
	store_ray(vec4(sky_light(dir), 1e5));
}

// Inside geometry: count it, and shorten the distance so the probe does not see past the wall.
void store_backface(float t) {
	store_ray(vec4(0.0, 0.0, 0.0, -t * 0.2));
}

void store_hit(vec3 pos, vec3 normal, vec3 geometric_normal, vec3 dir, float t, vec3 albedo, vec3 emission) {
	VolumeData v = volume.data;
	vec3 radiance = albedo * direct_light(pos, normal, pos + geometric_normal * 0.01) + emission;
	if (v.bounce > 0.0) {
		// Infinite bounces: the hit reads the probes as they were last frame.
		vec4 indirect = probe_volume_sample(v, irradiance_atlas, depth_atlas, probe_offsets, linear_sampler, pos, normal, -dir, normal);
		radiance += albedo * indirect.rgb * v.bounce;
	}
	store_ray(vec4(radiance, t));
}
