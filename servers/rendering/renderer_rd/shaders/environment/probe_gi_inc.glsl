// Probe GI volumes: the volume description, the probe atlas layout and how a world position samples the probes.
// Shared by the probe passes (probe_gi.glsl, probe_gi_trace_rt.glsl) and by everything that shades ray hits
// (ray_tracing_scene_inc.glsl). Matches RendererRD::ProbeGI (probe_gi.h).

#include "../oct_inc.glsl"

#define PROBE_GI_PI 3.14159265359

#define IRRADIANCE_INTERIOR 6
#define IRRADIANCE_TILE 8
#define DEPTH_INTERIOR 14
#define DEPTH_TILE 16

#define PROBE_GI_MAX_VOLUMES 8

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
vec3 probe_ray_direction(uint ray_index, VolumeData v) {
	float n = float(v.rays_per_probe);
	float i = float(ray_index);
	float phi = 2.0 * PROBE_GI_PI * fract(i * 0.61803398875);
	float cos_theta = 1.0 - (2.0 * i + 1.0) / n;
	float sin_theta = sqrt(clamp(1.0 - cos_theta * cos_theta, 0.0, 1.0));
	vec3 d = vec3(cos(phi) * sin_theta, sin(phi) * sin_theta, cos_theta);
	return normalize(vec3(dot(v.ray_rotation[0].xyz, d), dot(v.ray_rotation[1].xyz, d), dot(v.ray_rotation[2].xyz, d)));
}

// Irradiance at a world point with a world normal, from one volume (DDGI, Majercik et al. 2019).
// Returns rgb = irradiance / PI (what a white Lambertian surface reflects), a = weight sum > 0 ? 1 : 0.
vec4 probe_volume_sample(VolumeData v, texture2D irradiance_atlas, texture2D depth_atlas, texture2D probe_offsets, sampler linear_sampler, vec3 world_pos, vec3 world_normal, vec3 view_dir, vec3 lookup_dir) {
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

// Full weight inside the box, fading to zero over blend_distance outside it (the probe grid clamps there).
float probe_volume_fade(VolumeData v, vec3 world_pos) {
	vec3 local_pos = (v.to_local * vec4(world_pos, 1.0)).xyz;
	vec3 outside = abs(local_pos) - v.half_size;
	float d = max(outside.x, max(outside.y, outside.z));
	if (d <= 0.0) {
		return 1.0;
	}
	return v.blend_distance > 0.0 ? clamp(1.0 - d / v.blend_distance, 0.0, 1.0) : 0.0;
}
