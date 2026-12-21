#[compute]

#version 450

#VERSION_DEFINES

// Probe GI volumes (DDGI-style irradiance probes with visibility).
// One shader, one mode per variant:
//   MODE_TRACE             trace rays from each probe being updated against the volume's BVH, light the hits
//   MODE_BLEND_IRRADIANCE  fold the rays into each probe's octahedral irradiance (hysteresis)
//   MODE_BLEND_DEPTH       fold the rays into each probe's octahedral depth moments (visibility)
//   MODE_BORDER_IRRADIANCE copy the 1-texel octahedral borders so bilinear sampling wraps
//   MODE_BORDER_DEPTH      same for the depth atlas
//   MODE_RELOCATE          move probes out of walls and off surfaces (offset per probe)
//   MODE_APPLY             per pixel: sample every volume and blend into the GI ambient/reflection buffers

#if defined(MODE_BLEND_IRRADIANCE) || defined(MODE_BORDER_IRRADIANCE)
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
#elif defined(MODE_BLEND_DEPTH) || defined(MODE_BORDER_DEPTH)
layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;
#elif defined(MODE_RELOCATE)
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
#else
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
#endif

#include "../oct_inc.glsl"

#define M_PI 3.14159265359

#define IRRADIANCE_INTERIOR 6
#define IRRADIANCE_TILE 8
#define DEPTH_INTERIOR 14
#define DEPTH_TILE 16

#define FLAG_TWO_SIDED 1u

#define SKY_MODE_NONE 0u
#define SKY_MODE_COLOR 1u
#define SKY_MODE_SKY 2u

struct VolumeData {
	mat4 to_world; // Volume local space (a box centered at the origin) to world.
	mat4 to_local;

	vec3 half_size;
	float energy;

	ivec3 probe_counts;
	int rays_per_probe;

	vec3 probe_spacing;
	float normal_bias;

	float view_bias;
	float hysteresis;
	float max_depth;
	float blend_distance;

	float bounce;
	float sky_energy;
	uint sky_mode;
	uint light_count;

	vec4 sky_color_or_orientation; // Color for SKY_MODE_COLOR, sky orientation quaternion xyz + sign for SKY_MODE_SKY.

	vec2 sky_border_size;
	float specular_energy;
	float specular_roughness_start;

	vec4 ray_rotation[3]; // Random rotation for this update's ray directions (rows).

	uint probe_offset; // First probe updated this frame (round robin).
	uint probe_update_count;
	uint probe_count;
	uint node_count;
};

// Octahedral helpers (oct_inc.glsl provides vec3_to_oct / oct_to_vec3 in [-1, 1]).

ivec2 probe_tile(int probe_index, ivec3 counts) {
	int x = probe_index % counts.x;
	int y = (probe_index / counts.x) % counts.y;
	int z = probe_index / (counts.x * counts.y);
	return ivec2(x + z * counts.x, y);
}

ivec3 probe_coord_from_index(int probe_index, ivec3 counts) {
	return ivec3(probe_index % counts.x, (probe_index / counts.x) % counts.y, probe_index / (counts.x * counts.y));
}

int probe_index_from_coord(ivec3 coord, ivec3 counts) {
	return coord.x + coord.y * counts.x + coord.z * counts.x * counts.y;
}

vec3 probe_local_position(ivec3 coord, VolumeData v) {
	return -v.half_size + vec3(coord) * v.probe_spacing;
}

vec3 probe_world_position(ivec3 coord, VolumeData v) {
	return (v.to_world * vec4(probe_local_position(coord, v), 1.0)).xyz;
}

// Spherical Fibonacci directions, rotated per update so the probes see new directions every frame.
vec3 ray_direction(uint ray_index, VolumeData v) {
	float n = float(v.rays_per_probe);
	float i = float(ray_index);
	float phi = 2.0 * M_PI * fract(i * 0.61803398875);
	float cos_theta = 1.0 - (2.0 * i + 1.0) / n;
	float sin_theta = sqrt(clamp(1.0 - cos_theta * cos_theta, 0.0, 1.0));
	vec3 d = vec3(cos(phi) * sin_theta, sin(phi) * sin_theta, cos_theta);
	return normalize(vec3(dot(v.ray_rotation[0].xyz, d), dot(v.ray_rotation[1].xyz, d), dot(v.ray_rotation[2].xyz, d)));
}

#if defined(MODE_TRACE) || defined(MODE_APPLY)

// Irradiance at a world point with a world normal, from one volume (DDGI, Majercik et al. 2019).
// Returns rgb = irradiance / PI (what a white Lambertian surface reflects), a = weight sum > 0 ? 1 : 0.
vec4 sample_volume(VolumeData v, texture2D irradiance_atlas, texture2D depth_atlas, texture2D probe_offsets, sampler linear_sampler, vec3 world_pos, vec3 world_normal, vec3 view_dir, vec3 lookup_dir) {
	// Probe rays are traced in world space, so directions stay in world space; only the grid lookup is local.
	float min_spacing = min(v.probe_spacing.x, min(v.probe_spacing.y, v.probe_spacing.z));
	vec3 world_scale = vec3(length(v.to_world[0].xyz), length(v.to_world[1].xyz), length(v.to_world[2].xyz));
	min_spacing *= min(world_scale.x, min(world_scale.y, world_scale.z));
	vec3 biased_pos = world_pos + (world_normal * v.normal_bias + view_dir * v.view_bias) * min_spacing;
	vec3 local_pos = (v.to_local * vec4(biased_pos, 1.0)).xyz;

	vec3 grid_pos = (local_pos + v.half_size) / v.probe_spacing;
	ivec3 base = clamp(ivec3(floor(grid_pos)), ivec3(0), v.probe_counts - 2);
	vec3 alpha = clamp(grid_pos - vec3(base), vec3(0.0), vec3(1.0));

	vec2 irr_atlas_size = vec2(v.probe_counts.x * v.probe_counts.z, v.probe_counts.y) * float(IRRADIANCE_TILE);
	vec2 depth_atlas_size = vec2(v.probe_counts.x * v.probe_counts.z, v.probe_counts.y) * float(DEPTH_TILE);
	vec2 irr_oct = vec3_to_oct(normalize(lookup_dir));

	vec3 sum = vec3(0.0);
	float weight_sum = 0.0;

	for (int i = 0; i < 8; i++) {
		ivec3 offset = ivec3(i, i >> 1, i >> 2) & ivec3(1);
		ivec3 coord = base + offset;
		int index = probe_index_from_coord(coord, v.probe_counts);
		ivec2 tile = probe_tile(index, v.probe_counts);

		vec3 probe_pos = probe_world_position(coord, v) + texelFetch(sampler2D(probe_offsets, linear_sampler), probe_tile(index, v.probe_counts), 0).xyz;

		vec2 irr_uv = (vec2(tile * IRRADIANCE_TILE) + 1.0 + irr_oct * float(IRRADIANCE_INTERIOR)) / irr_atlas_size;
		vec4 irr = textureLod(sampler2D(irradiance_atlas, linear_sampler), irr_uv, 0.0);
		if (irr.a < 0.75) {
			continue; // Never updated (0) or inside geometry (0.5).
		}

		vec3 trilinear = mix(1.0 - alpha, alpha, vec3(offset));
		float trilinear_weight = trilinear.x * trilinear.y * trilinear.z;

		// Smooth backface: probes behind the surface count less, never zero.
		vec3 to_probe = normalize(probe_pos - world_pos);
		float wrap = (dot(to_probe, world_normal) + 1.0) * 0.5;
		float weight = wrap * wrap + 0.2;

		// Visibility (Chebyshev on the probe's distance moments): stops light leaking through walls.
		vec3 probe_to_point = biased_pos - probe_pos;
		float dist = length(probe_to_point);
		vec2 depth_oct = vec3_to_oct(probe_to_point / max(dist, 1e-4));
		vec2 depth_uv = (vec2(tile * DEPTH_TILE) + 1.0 + depth_oct * float(DEPTH_INTERIOR)) / depth_atlas_size;
		vec2 moments = textureLod(sampler2D(depth_atlas, linear_sampler), depth_uv, 0.0).rg;
		float mean = moments.x;
		float variance = abs(mean * mean - moments.y);
		float chebyshev = 1.0;
		if (dist > mean) {
			float d = dist - mean;
			chebyshev = variance / (variance + d * d);
			chebyshev = max(chebyshev * chebyshev * chebyshev, 0.0);
		}
		weight *= max(0.05, chebyshev);
		weight = max(1e-6, weight);

		// Crush tiny weights so dark probes behind walls do not tint the result.
		const float crush = 0.2;
		if (weight < crush) {
			weight *= weight * weight / (crush * crush);
		}

		weight *= trilinear_weight;

		// Blend in sqrt space (perceptual), as the reference implementation does.
		sum += weight * sqrt(max(irr.rgb, vec3(0.0)));
		weight_sum += weight;
	}

	if (weight_sum <= 0.0) {
		return vec4(0.0);
	}
	vec3 result = sum / weight_sum;
	return vec4(result * result, 1.0);
}

#endif

/////////////////////////////////////////////////////////////////////////////////
#ifdef MODE_TRACE

struct BVHNode {
	vec4 min_left; // xyz min, w: right child index (inner) or first triangle (leaf), as uint bits
	vec4 max_count; // xyz max, w: triangle count as uint bits (0 = inner node, left child is the next node)
};

struct Triangle {
	vec4 v0_albedo; // w: albedo rgba8
	vec4 e1_emission_rg; // w: emission rg (half2)
	vec4 e2_emission_b_flags; // w: emission b (half) | flags << 16
};

struct Light {
	vec4 position_type; // w: 0 directional, 1 omni, 2 spot
	vec4 direction_range; // xyz: direction the light travels, w: range
	vec4 color_attenuation; // rgb: linear color * energy * indirect energy, w: distance attenuation exponent
	vec4 spot; // x: cos(spot angle), y: spot attenuation, z: casts shadows (0/1)
};

layout(set = 0, binding = 0, std430) restrict readonly buffer BVH {
	BVHNode data[];
}
bvh;

layout(set = 0, binding = 1, std430) restrict readonly buffer Triangles {
	Triangle data[];
}
triangles;

layout(set = 0, binding = 2, std430) restrict readonly buffer Lights {
	Light data[];
}
lights;

layout(set = 0, binding = 3, std140) uniform Volume {
	VolumeData data;
}
volume;

layout(rgba32f, set = 0, binding = 4) uniform restrict writeonly image2D ray_data;

layout(set = 0, binding = 5) uniform texture2D irradiance_atlas;
layout(set = 0, binding = 6) uniform texture2D depth_atlas;
layout(set = 0, binding = 7) uniform sampler linear_sampler;

#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = 0, binding = 8) uniform texture2DArray sky_radiance;
#else
layout(set = 0, binding = 8) uniform texture2D sky_radiance;
#endif
layout(set = 0, binding = 9) uniform sampler linear_sampler_mipmaps;
layout(set = 0, binding = 10) uniform texture2D probe_offsets;

vec3 unpack_rgb_half(vec4 a, vec4 b) {
	vec2 rg = unpackHalf2x16(floatBitsToUint(a.w));
	float bl = unpackHalf2x16(floatBitsToUint(b.w) & 0xFFFFu).x;
	return vec3(rg, bl);
}

bool ray_box(vec3 origin, vec3 inv_dir, vec3 bmin, vec3 bmax, float t_max, out float t_near) {
	vec3 t0 = (bmin - origin) * inv_dir;
	vec3 t1 = (bmax - origin) * inv_dir;
	vec3 tmin = min(t0, t1);
	vec3 tmax = max(t0, t1);
	t_near = max(max(tmin.x, tmin.y), max(tmin.z, 0.0));
	float t_far = min(min(tmax.x, tmax.y), min(tmax.z, t_max));
	return t_near <= t_far;
}

#define STACK_SIZE 48

// Closest hit (or any hit when p_any is true). Front faces are clockwise, as everywhere in Godot.
bool trace(vec3 origin, vec3 dir, float t_max, bool p_any, out float r_t, out uint r_tri, out bool r_backface) {
	vec3 inv_dir = 1.0 / mix(dir, vec3(1e-8), lessThan(abs(dir), vec3(1e-8)));
	uint stack[STACK_SIZE];
	int sp = 0;
	stack[sp++] = 0u;
	float best = t_max;
	bool found = false;
	r_tri = 0u;
	r_backface = false;

	if (volume.data.node_count == 0u) {
		r_t = t_max;
		return false;
	}

	while (sp > 0) {
		uint node_index = stack[--sp];
		BVHNode node = bvh.data[node_index];
		float t_node;
		if (!ray_box(origin, inv_dir, node.min_left.xyz, node.max_count.xyz, best, t_node)) {
			continue;
		}
		uint count = floatBitsToUint(node.max_count.w);
		uint first_or_right = floatBitsToUint(node.min_left.w);
		if (count == 0u) {
			if (sp + 2 <= STACK_SIZE) {
				stack[sp++] = first_or_right;
				stack[sp++] = node_index + 1u;
			}
			continue;
		}
		for (uint i = 0u; i < count; i++) {
			Triangle tri = triangles.data[first_or_right + i];
			vec3 e1 = tri.e1_emission_rg.xyz;
			vec3 e2 = tri.e2_emission_b_flags.xyz;
			vec3 p = cross(dir, e2);
			float det = dot(e1, p);
			if (abs(det) < 1e-10) {
				continue;
			}
			float inv_det = 1.0 / det;
			vec3 s = origin - tri.v0_albedo.xyz;
			float u = dot(s, p) * inv_det;
			if (u < 0.0 || u > 1.0) {
				continue;
			}
			vec3 q = cross(s, e1);
			float w = dot(dir, q) * inv_det;
			if (w < 0.0 || u + w > 1.0) {
				continue;
			}
			float t = dot(e2, q) * inv_det;
			if (t > 1e-4 && t < best) {
				best = t;
				found = true;
				r_tri = first_or_right + i;
				uint flags = floatBitsToUint(tri.e2_emission_b_flags.w) >> 16;
				r_backface = det > 0.0 && (flags & FLAG_TWO_SIDED) == 0u;
				if (p_any) {
					r_t = best;
					return true;
				}
			}
		}
	}
	r_t = best;
	return found;
}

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

vec3 direct_light(vec3 pos, vec3 normal) {
	vec3 result = vec3(0.0);
	vec3 shadow_origin = pos + normal * 0.01;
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
		if (l.spot.z > 0.5) {
			float t;
			uint tri;
			bool backface;
			if (trace(shadow_origin, to_light, dist - 0.02, true, t, tri, backface)) {
				continue;
			}
		}
		result += l.color_attenuation.rgb * n_dot_l * attenuation;
	}
	return result;
}

void main() {
	VolumeData v = volume.data;
	uint ray_index = gl_GlobalInvocationID.x;
	uint update_slot = gl_GlobalInvocationID.y;
	if (ray_index >= uint(v.rays_per_probe) || update_slot >= v.probe_update_count) {
		return;
	}
	int probe_index = int((v.probe_offset + update_slot) % v.probe_count);
	ivec3 coord = probe_coord_from_index(probe_index, v.probe_counts);
	vec3 origin = probe_world_position(coord, v) + texelFetch(sampler2D(probe_offsets, linear_sampler), probe_tile(probe_index, v.probe_counts), 0).xyz;
	vec3 dir = ray_direction(ray_index, v);

	float t;
	uint tri_index;
	bool backface;
	vec4 result;
	if (!trace(origin, dir, 1e5, false, t, tri_index, backface)) {
		result = vec4(sky_light(dir), 1e5);
	} else if (backface) {
		// Inside geometry: count it, and shorten the distance so the probe does not see past the wall.
		result = vec4(0.0, 0.0, 0.0, -t * 0.2);
	} else {
		Triangle tri = triangles.data[tri_index];
		vec3 e1 = tri.e1_emission_rg.xyz;
		vec3 e2 = tri.e2_emission_b_flags.xyz;
		vec3 normal = normalize(cross(e2, e1));
		if (dot(normal, dir) > 0.0) {
			normal = -normal; // Two-sided surface seen from its back.
		}
		vec3 pos = origin + dir * t;
		vec3 albedo = unpackUnorm4x8(floatBitsToUint(tri.v0_albedo.w)).rgb;
		vec3 emission = unpack_rgb_half(tri.e1_emission_rg, tri.e2_emission_b_flags);

		vec3 radiance = albedo * direct_light(pos, normal) + emission;
		if (v.bounce > 0.0) {
			// Infinite bounces: the hit reads the probes as they were last frame.
			vec4 indirect = sample_volume(v, irradiance_atlas, depth_atlas, probe_offsets, linear_sampler, pos, normal, -dir, normal);
			radiance += albedo * indirect.rgb * v.bounce;
		}
		result = vec4(radiance, t);
	}
	imageStore(ray_data, ivec2(ray_index, update_slot), result);
}

#endif

/////////////////////////////////////////////////////////////////////////////////
#if defined(MODE_BLEND_IRRADIANCE) || defined(MODE_BLEND_DEPTH)

layout(set = 0, binding = 3, std140) uniform Volume {
	VolumeData data;
}
volume;

layout(rgba32f, set = 0, binding = 4) uniform restrict readonly image2D ray_data;

#ifdef MODE_BLEND_IRRADIANCE
layout(rgba16f, set = 0, binding = 5) uniform restrict image2D atlas;
#define INTERIOR IRRADIANCE_INTERIOR
#define TILE IRRADIANCE_TILE
#else
layout(rg16f, set = 0, binding = 5) uniform restrict image2D atlas;
#define INTERIOR DEPTH_INTERIOR
#define TILE DEPTH_TILE
#endif

void main() {
	VolumeData v = volume.data;
	uint update_slot = gl_WorkGroupID.x;
	ivec2 texel = ivec2(gl_LocalInvocationID.xy);
	if (update_slot >= v.probe_update_count || any(greaterThanEqual(texel, ivec2(INTERIOR)))) {
		return;
	}
	int probe_index = int((v.probe_offset + update_slot) % v.probe_count);
	ivec2 tile = probe_tile(probe_index, v.probe_counts);
	ivec2 atlas_pos = tile * TILE + 1 + texel;

	vec3 texel_dir = oct_to_vec3((vec2(texel) + 0.5) / float(INTERIOR) * 2.0 - 1.0);

#ifdef MODE_BLEND_IRRADIANCE
	vec3 sum = vec3(0.0);
	float weight_sum = 0.0;
	uint backfaces = 0u;
	for (int r = 0; r < v.rays_per_probe; r++) {
		vec4 ray = imageLoad(ray_data, ivec2(r, update_slot));
		vec3 ray_dir = ray_direction(uint(r), v);
		if (ray.a < 0.0) {
			backfaces++;
		}
		float w = max(0.0, dot(texel_dir, ray_dir));
		sum += ray.rgb * w;
		weight_sum += w;
	}
	vec3 irradiance = weight_sum > 0.0 ? sum / weight_sum : vec3(0.0);
	vec4 previous = imageLoad(atlas, atlas_pos);
	float hysteresis = previous.a > 0.0 ? v.hysteresis : 0.0; // First update: no history.
	// Big changes (sun moved, a light switched, a wall fell) converge faster than noise does.
	vec3 delta = abs(irradiance - previous.rgb);
	if (max(delta.r, max(delta.g, delta.b)) > 0.25 * max(max(previous.r, max(previous.g, previous.b)), 0.02)) {
		hysteresis *= 0.75;
	}
	irradiance = mix(irradiance, previous.rgb, hysteresis);
	// Alpha: 1 = valid, 0.5 = inside geometry (too many backface hits), 0 = never updated.
	float valid = float(backfaces) < 0.25 * float(v.rays_per_probe) ? 1.0 : 0.5;
	imageStore(atlas, atlas_pos, vec4(irradiance, valid));
#else
	vec2 sum = vec2(0.0);
	float weight_sum = 0.0;
	for (int r = 0; r < v.rays_per_probe; r++) {
		vec4 ray = imageLoad(ray_data, ivec2(r, update_slot));
		vec3 ray_dir = ray_direction(uint(r), v);
		float w = max(0.0, dot(texel_dir, ray_dir));
		w = pow(w, 50.0);
		float d = min(abs(ray.a), v.max_depth);
		sum += vec2(d, d * d) * w;
		weight_sum += w;
	}
	vec2 moments = weight_sum > 1e-6 ? sum / weight_sum : vec2(v.max_depth, v.max_depth * v.max_depth);
	vec4 previous = imageLoad(atlas, atlas_pos);
	float hysteresis = previous.r > 0.0 ? v.hysteresis : 0.0;
	moments = mix(moments, previous.rg, hysteresis);
	imageStore(atlas, atlas_pos, vec4(moments, 0.0, 0.0));
#endif
}

#endif

/////////////////////////////////////////////////////////////////////////////////
#ifdef MODE_RELOCATE

// Moves probes out of walls and away from surfaces they sit on (as RTXGI does), so a probe grid laid over any
// building ends up in open air. One thread per probe updated this frame; offsets live in a small texture.

layout(set = 0, binding = 3, std140) uniform Volume {
	VolumeData data;
}
volume;

layout(rgba32f, set = 0, binding = 4) uniform restrict readonly image2D ray_data;
layout(rgba32f, set = 0, binding = 5) uniform restrict image2D probe_offsets;

void main() {
	VolumeData v = volume.data;
	uint update_slot = gl_GlobalInvocationID.x;
	if (update_slot >= v.probe_update_count) {
		return;
	}
	int probe_index = int((v.probe_offset + update_slot) % v.probe_count);
	ivec2 texel = probe_tile(probe_index, v.probe_counts);
	vec3 offset = imageLoad(probe_offsets, texel).xyz;

	vec3 world_scale = vec3(length(v.to_world[0].xyz), length(v.to_world[1].xyz), length(v.to_world[2].xyz));
	vec3 spacing = v.probe_spacing * world_scale;
	float min_spacing = min(spacing.x, min(spacing.y, spacing.z));
	float min_frontface = 0.25 * min_spacing;

	int backfaces = 0;
	float closest_back = 1e27;
	vec3 closest_back_dir = vec3(0.0);
	float closest_front = 1e27;
	vec3 closest_front_dir = vec3(0.0);
	float farthest_front = 0.0;
	vec3 farthest_front_dir = vec3(0.0);
	for (int r = 0; r < v.rays_per_probe; r++) {
		vec4 ray = imageLoad(ray_data, ivec2(r, update_slot));
		vec3 dir = ray_direction(uint(r), v);
		if (ray.a < 0.0) {
			backfaces++;
			float d = -ray.a * 5.0; // Stored shortened by 0.2.
			if (d < closest_back) {
				closest_back = d;
				closest_back_dir = dir;
			}
		} else {
			if (ray.a < closest_front) {
				closest_front = ray.a;
				closest_front_dir = dir;
			}
			if (ray.a > farthest_front) {
				farthest_front = ray.a;
				farthest_front_dir = dir;
			}
		}
	}

	vec3 full_offset = vec3(1e27);
	if (float(backfaces) > 0.25 * float(v.rays_per_probe)) {
		// Inside geometry: step through the nearest backface into open air.
		full_offset = offset + closest_back_dir * (closest_back + min_frontface * 0.5);
	} else if (closest_front < min_frontface) {
		// Too close to a surface: move toward open space, unless that is where the surface is.
		if (dot(closest_front_dir, farthest_front_dir) <= 0.0) {
			full_offset = offset + farthest_front_dir * min(farthest_front, min_spacing * 0.5);
		}
	} else if (closest_front > min_frontface + 0.25 * min_spacing && dot(offset, offset) > 0.0) {
		// Plenty of room: drift back toward the grid point.
		float back = min(closest_front - min_frontface, length(offset));
		full_offset = offset - normalize(offset) * back;
	}

	// Never leave the probe's own cell (45% of the spacing), so the grid stays a grid.
	vec3 local_offset = mat3(v.to_local) * full_offset;
	if (all(lessThan(abs(local_offset), v.probe_spacing * 0.45))) {
		offset = full_offset;
	}
	imageStore(probe_offsets, texel, vec4(offset, 0.0));
}

#endif

/////////////////////////////////////////////////////////////////////////////////
#if defined(MODE_BORDER_IRRADIANCE) || defined(MODE_BORDER_DEPTH)

layout(set = 0, binding = 3, std140) uniform Volume {
	VolumeData data;
}
volume;

#ifdef MODE_BORDER_IRRADIANCE
layout(rgba16f, set = 0, binding = 5) uniform restrict image2D atlas;
#define TILE IRRADIANCE_TILE
#else
layout(rg16f, set = 0, binding = 5) uniform restrict image2D atlas;
#define TILE DEPTH_TILE
#endif

void main() {
	VolumeData v = volume.data;
	uint update_slot = gl_WorkGroupID.x;
	ivec2 t = ivec2(gl_LocalInvocationID.xy);
	if (update_slot >= v.probe_update_count) {
		return;
	}
	const int last = TILE - 1;
	bool border = t.x == 0 || t.y == 0 || t.x == last || t.y == last;
	if (!border) {
		return;
	}
	ivec2 src;
	if ((t.x == 0 || t.x == last) && (t.y == 0 || t.y == last)) {
		// Corners take the diagonally opposite interior corner.
		src = ivec2(t.x == 0 ? last - 1 : 1, t.y == 0 ? last - 1 : 1);
	} else if (t.y == 0) {
		src = ivec2(last - t.x, 1);
	} else if (t.y == last) {
		src = ivec2(last - t.x, last - 1);
	} else if (t.x == 0) {
		src = ivec2(1, last - t.y);
	} else {
		src = ivec2(last - 1, last - t.y);
	}
	int probe_index = int((v.probe_offset + update_slot) % v.probe_count);
	ivec2 origin = probe_tile(probe_index, v.probe_counts) * TILE;
	imageStore(atlas, origin + t, imageLoad(atlas, origin + src));
}

#endif

/////////////////////////////////////////////////////////////////////////////////
#ifdef MODE_APPLY

#define MAX_VOLUMES 8

layout(set = 0, binding = 0, std140) uniform Volumes {
	VolumeData data[MAX_VOLUMES];
}
volumes;

layout(set = 0, binding = 1) uniform texture2D irradiance_atlases[MAX_VOLUMES];
layout(set = 0, binding = 2) uniform texture2D depth_atlases[MAX_VOLUMES];
layout(set = 0, binding = 3) uniform sampler linear_sampler;

layout(set = 0, binding = 4) uniform texture2D depth_buffer;
layout(set = 0, binding = 5) uniform texture2D normal_roughness_buffer;

layout(rgba16f, set = 0, binding = 6) uniform restrict image2D ambient_buffer;
layout(rgba16f, set = 0, binding = 7) uniform restrict image2D reflection_buffer;

layout(set = 0, binding = 9) uniform texture2D probe_offset_textures[MAX_VOLUMES];

layout(set = 0, binding = 8, std140) uniform SceneData {
	mat4x4 inv_projection[2];
	mat4x4 cam_transform;
	vec4 eye_offset[2];

	ivec2 screen_size;
	float pad1;
	float pad2;
}
scene_data;

layout(push_constant, std430) uniform Params {
	vec4 proj_info;

	float z_near;
	float z_far;
	uint volume_count;
	uint view_index;

	bool orthogonal;
	bool half_res;
	bool use_full_projection_matrix;
	uint pad;
}
params;

vec3 reconstruct_position(ivec2 screen_pos) {
	if (params.use_full_projection_matrix) {
		vec4 pos;
		pos.xy = (2.0 * vec2(screen_pos) / vec2(scene_data.screen_size)) - 1.0;
		pos.z = texelFetch(sampler2D(depth_buffer, linear_sampler), screen_pos, 0).r;
		pos.w = 1.0;
		pos = scene_data.inv_projection[params.view_index] * pos;
		return pos.xyz / pos.w;
	}
	vec3 pos;
	pos.z = texelFetch(sampler2D(depth_buffer, linear_sampler), screen_pos, 0).r;
	pos.z = pos.z * 2.0 - 1.0;
	if (params.orthogonal) {
		pos.z = -(pos.z * (params.z_far - params.z_near) - (params.z_far + params.z_near)) / 2.0;
	} else {
		pos.z = 2.0 * params.z_near * params.z_far / (params.z_far + params.z_near + pos.z * (params.z_far - params.z_near));
	}
	pos.z = -pos.z;
	pos.xy = vec2(screen_pos) * params.proj_info.xy + params.proj_info.zw;
	if (!params.orthogonal) {
		pos.xy *= pos.z;
	}
	pos.y = -pos.y;
	return pos;
}

// Full weight inside the box, fading to zero over blend_distance outside it (the probe grid clamps there).
float volume_fade(VolumeData v, vec3 world_pos) {
	vec3 local_pos = (v.to_local * vec4(world_pos, 1.0)).xyz;
	vec3 outside = abs(local_pos) - v.half_size;
	float d = max(outside.x, max(outside.y, outside.z));
	if (d <= 0.0) {
		return 1.0;
	}
	return v.blend_distance > 0.0 ? clamp(1.0 - d / v.blend_distance, 0.0, 1.0) : 0.0;
}

void main() {
	ivec2 out_pos = ivec2(gl_GlobalInvocationID.xy);
	ivec2 pos = params.half_res ? out_pos << 1 : out_pos;
	if (any(greaterThanEqual(pos, scene_data.screen_size))) {
		return;
	}

	vec4 normal_roughness = texelFetch(sampler2D(normal_roughness_buffer, linear_sampler), pos, 0);
	if (dot(normal_roughness.xyz, normal_roughness.xyz) < 0.01) {
		return; // Sky or nothing written.
	}
	vec3 normal = normalize(normal_roughness.xyz * 2.0 - 1.0);
	float roughness = normal_roughness.w;
	if (roughness > 0.5) {
		roughness = 1.0 - roughness; // Dynamic objects store roughness flipped.
	}
	roughness /= (127.0 / 255.0);

	vec3 view_pos = reconstruct_position(pos);
	vec3 world_pos = (scene_data.cam_transform * vec4(view_pos - scene_data.eye_offset[params.view_index].xyz, 1.0)).xyz;
	vec3 world_normal = normalize(mat3(scene_data.cam_transform) * normal);
	vec3 cam_pos = scene_data.cam_transform[3].xyz;
	vec3 view_dir = normalize(cam_pos - world_pos);
	vec3 reflection = reflect(-view_dir, world_normal);

	// Volumes come sorted smallest first: an inner (room) volume wins over the outer one and fades into it.
	vec3 ambient = vec3(0.0);
	vec3 specular = vec3(0.0);
	float coverage = 0.0;
	float spec_coverage = 0.0;
	for (uint i = 0u; i < params.volume_count && coverage < 0.999; i++) {
		VolumeData v = volumes.data[i];
		float fade = volume_fade(v, world_pos);
		if (fade <= 0.0) {
			continue;
		}
		vec4 irr = sample_volume(v, irradiance_atlases[i], depth_atlases[i], probe_offset_textures[i], linear_sampler, world_pos, world_normal, view_dir, world_normal);
		if (irr.a <= 0.0) {
			continue;
		}
		float w = fade * (1.0 - coverage);
		ambient += irr.rgb * v.energy * w;
		coverage += w;

		// Rough surfaces take their reflection from the probes too, so interiors stop reflecting the sky.
		float spec_amount = smoothstep(v.specular_roughness_start, 1.0, roughness);
		if (spec_amount > 0.0 && v.specular_energy > 0.0) {
			vec4 spec = sample_volume(v, irradiance_atlases[i], depth_atlases[i], probe_offset_textures[i], linear_sampler, world_pos, world_normal, view_dir, reflection);
			float sw = fade * spec_amount * (1.0 - spec_coverage);
			specular += spec.rgb * v.energy * v.specular_energy * sw;
			spec_coverage += sw;
		}
	}

	if (coverage <= 0.0) {
		return;
	}

	vec4 dst = imageLoad(ambient_buffer, out_pos);
	vec4 src = vec4(ambient / coverage, coverage);
	vec4 res;
	res.a = dst.a * (1.0 - src.a) + src.a;
	res.rgb = res.a > 0.0 ? (dst.rgb * dst.a * (1.0 - src.a) + src.rgb * src.a) / res.a : vec3(0.0);
	imageStore(ambient_buffer, out_pos, res);

	if (spec_coverage > 0.0) {
		vec4 rdst = imageLoad(reflection_buffer, out_pos);
		vec4 rsrc = vec4(specular / spec_coverage, spec_coverage);
		vec4 rres;
		rres.a = rdst.a * (1.0 - rsrc.a) + rsrc.a;
		rres.rgb = rres.a > 0.0 ? (rdst.rgb * rdst.a * (1.0 - rsrc.a) + rsrc.rgb * rsrc.a) / rres.a : vec3(0.0);
		imageStore(reflection_buffer, out_pos, rres);
	}
}

#endif
