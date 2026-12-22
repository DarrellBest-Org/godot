// Probe GI volumes: the volume description, the probe atlas layout and how a world position samples the probes.
// Shared by the probe passes (probe_gi.glsl, probe_gi_trace_rt.glsl) and by everything that shades ray hits
// (ray_tracing_scene_inc.glsl). Matches RendererRD::ProbeGI (probe_gi.h).

#include "../oct_inc.glsl"

#define PROBE_GI_PI 3.14159265359

#define IRRADIANCE_INTERIOR 6
#define IRRADIANCE_TILE 8
#define DEPTH_INTERIOR 14
#define DEPTH_TILE 16

#define SKY_MODE_NONE 0u
#define SKY_MODE_COLOR 1u
#define SKY_MODE_SKY 2u

#define PROBE_GI_MAX_VOLUMES 8
#define PROBE_GI_MAX_LIGHTS 64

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

// The probes around a surface, and how much each counts for it.
struct ProbeWeights {
	ivec2 tiles[8];
	float weights[8];
};

ProbeWeights probe_volume_weights(VolumeData v, texture2D depth_atlas, texture2D probe_offsets, sampler linear_sampler, vec3 world_pos, vec3 world_normal, vec3 view_dir) {
	// Probe rays are traced in world space, so directions stay in world space; only the grid lookup is local.
	float min_spacing = min(v.probe_spacing.x, min(v.probe_spacing.y, v.probe_spacing.z));
	vec3 world_scale = vec3(length(v.to_world[0].xyz), length(v.to_world[1].xyz), length(v.to_world[2].xyz));
	min_spacing *= min(world_scale.x, min(world_scale.y, world_scale.z));
	vec3 biased_pos = world_pos + (world_normal * v.normal_bias + view_dir * v.view_bias) * min_spacing;
	vec3 local_pos = (v.to_local * vec4(biased_pos, 1.0)).xyz;

	vec3 grid_pos = (local_pos + v.half_size) / v.probe_spacing;
	ivec3 base = clamp(ivec3(floor(grid_pos)), ivec3(0), v.probe_counts - 2);
	vec3 alpha = clamp(grid_pos - vec3(base), vec3(0.0), vec3(1.0));

	vec2 depth_atlas_size = vec2(v.probe_counts.x * v.probe_counts.z, v.probe_counts.y) * float(DEPTH_TILE);

	ProbeWeights result;
	for (int i = 0; i < 8; i++) {
		ivec3 offset = ivec3(i, i >> 1, i >> 2) & ivec3(1);
		ivec3 coord = base + offset;
		ivec2 tile = probe_tile(probe_index_from_coord(coord, v.probe_counts), v.probe_counts);

		vec3 probe_pos = probe_world_position(coord, v) + texelFetch(sampler2D(probe_offsets, linear_sampler), tile, 0).xyz;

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

		result.tiles[i] = tile;
		result.weights[i] = weight * trilinear_weight;
	}
	return result;
}

// Irradiance / PI for a world direction (what a white Lambertian surface reflects), a = weight sum > 0 ? 1 : 0.
vec4 probe_volume_irradiance(VolumeData v, ProbeWeights p_weights, texture2D irradiance_atlas, sampler linear_sampler, vec3 lookup_dir) {
	vec2 irr_atlas_size = vec2(v.probe_counts.x * v.probe_counts.z, v.probe_counts.y) * float(IRRADIANCE_TILE);
	vec2 irr_oct = vec3_to_oct(normalize(lookup_dir));

	vec3 sum = vec3(0.0);
	float weight_sum = 0.0;
	for (int i = 0; i < 8; i++) {
		vec2 irr_uv = (vec2(p_weights.tiles[i] * IRRADIANCE_TILE) + 1.0 + irr_oct * float(IRRADIANCE_INTERIOR)) / irr_atlas_size;
		vec4 irr = textureLod(sampler2D(irradiance_atlas, linear_sampler), irr_uv, 0.0);
		if (irr.a < 0.75) {
			continue; // Never updated (0) or inside geometry (0.5).
		}
		// Blend in sqrt space (perceptual), as the reference implementation does.
		sum += p_weights.weights[i] * sqrt(max(irr.rgb, vec3(0.0)));
		weight_sum += p_weights.weights[i];
	}

	if (weight_sum <= 0.0) {
		return vec4(0.0);
	}
	vec3 result = sum / weight_sum;
	return vec4(result * result, 1.0);
}

// Irradiance at a world point with a world normal, from one volume (DDGI, Majercik et al. 2019).
// Returns rgb = irradiance / PI (what a white Lambertian surface reflects), a = weight sum > 0 ? 1 : 0.
vec4 probe_volume_sample(VolumeData v, texture2D irradiance_atlas, texture2D depth_atlas, texture2D probe_offsets, sampler linear_sampler, vec3 world_pos, vec3 world_normal, vec3 view_dir, vec3 lookup_dir) {
	ProbeWeights weights = probe_volume_weights(v, depth_atlas, probe_offsets, linear_sampler, world_pos, world_normal, view_dir);
	return probe_volume_irradiance(v, weights, irradiance_atlas, linear_sampler, lookup_dir);
}

// Radiance that arrives from a world direction. Irradiance is the light of a whole hemisphere: the cosine lobe has scaled
// the first two bands of its spherical harmonics by 2/3 and 1/4, which this undoes. Six lookups are enough to tell the bands
// apart along one axis. a as above.
vec4 probe_volume_radiance(VolumeData v, ProbeWeights p_weights, texture2D irradiance_atlas, sampler linear_sampler, vec3 dir) {
	vec3 tangent = normalize(cross(abs(dir.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0), dir));
	vec3 bitangent = cross(dir, tangent);
	vec4 front = probe_volume_irradiance(v, p_weights, irradiance_atlas, linear_sampler, dir);
	vec3 back = probe_volume_irradiance(v, p_weights, irradiance_atlas, linear_sampler, -dir).rgb;
	vec3 sides = probe_volume_irradiance(v, p_weights, irradiance_atlas, linear_sampler, tangent).rgb;
	sides += probe_volume_irradiance(v, p_weights, irradiance_atlas, linear_sampler, -tangent).rgb;
	sides += probe_volume_irradiance(v, p_weights, irradiance_atlas, linear_sampler, bitangent).rgb;
	sides += probe_volume_irradiance(v, p_weights, irradiance_atlas, linear_sampler, -bitangent).rgb;

	vec3 band_0 = (front.rgb + back + sides) / 6.0;
	vec3 band_1 = (front.rgb - back) * 0.5;
	vec3 band_2 = (front.rgb + back) * 0.5 - band_0;
	// Two bands ring next to strong light.
	return vec4(clamp(band_0 + band_1 * 1.5 + band_2 * 4.0, vec3(0.0), front.rgb * 1.5), front.a);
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

// What rays that leave the scene see. The sky is its radiance octmap, slightly blurred to keep down the noise.
#ifdef USE_RADIANCE_OCTMAP_ARRAY
vec3 probe_sky_light(VolumeData v, texture2DArray sky_radiance, sampler mipmap_sampler, vec3 dir) {
#else
vec3 probe_sky_light(VolumeData v, texture2D sky_radiance, sampler mipmap_sampler, vec3 dir) {
#endif
	if (v.sky_mode == SKY_MODE_COLOR) {
		return v.sky_color_or_orientation.rgb * v.sky_energy;
	} else if (v.sky_mode == SKY_MODE_SKY) {
		vec4 q = vec4(v.sky_color_or_orientation.xyz, v.sky_color_or_orientation.w * sqrt(max(0.0, 1.0 - dot(v.sky_color_or_orientation.xyz, v.sky_color_or_orientation.xyz))));
		vec3 sky_dir = cross(q.xyz, dir);
		sky_dir = dir + ((sky_dir * q.w) + cross(q.xyz, sky_dir)) * 2.0;
		vec2 uv = vec3_to_oct_with_border(sky_dir, v.sky_border_size);
#ifdef USE_RADIANCE_OCTMAP_ARRAY
		return textureLod(sampler2DArray(sky_radiance, mipmap_sampler), vec3(uv, 0.0), 2.0).rgb * v.sky_energy;
#else
		return textureLod(sampler2D(sky_radiance, mipmap_sampler), uv, 2.0).rgb * v.sky_energy;
#endif
	}
	return vec3(0.0);
}

// A real-time light as ProbeGIVolume collects them.
struct ProbeLight {
	vec4 position_type; // w: 0 directional, 1 omni, 2 spot
	vec4 direction_range; // xyz: direction the light travels, w: range
	vec4 color_attenuation; // rgb: linear color * energy * indirect energy, w: distance attenuation exponent
	vec4 spot; // x: cos(spot angle), y: spot attenuation, z: casts shadows (0/1)
};

float probe_light_attenuation(float distance, float inv_range, float decay) {
	float nd = distance * inv_range;
	nd *= nd;
	nd *= nd;
	nd = max(1.0 - nd, 0.0);
	nd *= nd;
	return nd * pow(max(distance, 0.0001), -decay);
}

// Light arriving at a surface from one light, shadows left out. Shadow rays go dist along to_light.
vec3 probe_light_irradiance(ProbeLight l, vec3 pos, vec3 normal, out vec3 to_light, out float dist) {
	uint type = uint(l.position_type.w);
	float attenuation = 1.0;
	if (type == 0u) {
		to_light = -l.direction_range.xyz;
		dist = 1e5;
	} else {
		vec3 rel = l.position_type.xyz - pos;
		dist = length(rel);
		to_light = rel / max(dist, 1e-4);
		if (dist >= l.direction_range.w) {
			return vec3(0.0);
		}
		attenuation = probe_light_attenuation(dist, 1.0 / l.direction_range.w, l.color_attenuation.w);
		if (type == 2u) {
			float cutoff = l.spot.x;
			float scos = max(dot(-to_light, l.direction_range.xyz), cutoff);
			float rim = max(0.0001, (1.0 - scos) / max(1.0 - cutoff, 1e-6));
			attenuation *= 1.0 - pow(rim, l.spot.y);
		}
	}
	return l.color_attenuation.rgb * max(dot(normal, to_light), 0.0) * max(attenuation, 0.0);
}
