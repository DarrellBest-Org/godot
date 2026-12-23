#[compute]

#version 460

#VERSION_DEFINES

#ifdef MODE_TRACE
#extension GL_EXT_ray_query : require
#extension GL_EXT_nonuniform_qualifier : require
#endif

// Many shadowed omni, spot and area lights for a fixed number of shadow rays per pixel, in passes over the depth and
// normal prepass:
//
// MODE_TILES     Carries the lights that recently reached each 8x8 pixel tile over from the previous frame.
// MODE_TRACE     Adds up every light's unshadowed contribution, picks a few lights by how much they contribute and whether
//                they reached the tile before, and sends a shadow ray to a random point on each.
// MODE_TEMPORAL  Reprojects and accumulates.
// MODE_FILTER    Blurs along surfaces, where the noise calls for it.
// MODE_RESOLVE   Writes the light that the scene shader adds.
//
// Only the ratio between shadowed and unshadowed light is noisy, so only that is denoised. Normal maps, highlights and the
// falloff of the lights are in the unshadowed part, which is computed in full every frame. They stay sharp, and a lamp that
// is switched changes at once.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#ifdef MODE_TRACE
#define RT_SCENE_SET 0
#define RT_NO_PROBE_VOLUMES
// Blended materials cast no shadows, as in the shadow maps that the rays replace: lamps often sit in glass.
#define RT_IGNORE_INSTANCE_FLAGS RT_INSTANCE_FLAG_NO_SHADOW_MAP
#include "ray_tracing_scene_inc.glsl"

#define PASS_SET 1
#else
#define PASS_SET 0
#endif

layout(set = PASS_SET, binding = 0) uniform sampler2D source_depth;
layout(set = PASS_SET, binding = 1) uniform sampler2D source_normal_roughness;

layout(set = PASS_SET, binding = 2, std140) uniform Params {
	mat4 projection; // As the prepass used it, with depth correction and jitter.
	mat4 inv_projection;
	mat4 cam_to_world;
	mat4 view_to_prev_view;
	mat4 prev_projection; // The previous frame's, but with this frame's jitter.

	ivec2 size;
	uint frame;
	bool orthogonal;

	float pixel_size; // World size of a pixel: at distance 1.0, or everywhere if orthogonal.
	float lod_threshold; // In pixels.
	bool history_valid;
	uint samples; // Shadow rays per pixel.

	uint cluster_shift;
	uint cluster_width;
	uint cluster_type_size;
	uint max_cluster_element_count_div_32;

	float z_far;
	bool denoise;
	uint pad0;
	uint pad1;
}
params;

#define TILE_SIZE 8
#define MAX_FRAMES 32.0

// Pixels without a surface have this in the alpha channel of the diffuse ratio.
#define NO_SURFACE -1.0

#include "ray_tracing_screen_inc.glsl"

float luminance(vec3 p_color) {
	return dot(p_color, vec3(0.2126, 0.7152, 0.0722));
}

vec2 normal_to_oct(vec3 n) {
	n /= abs(n.x) + abs(n.y) + abs(n.z);
	return n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * mix(vec2(-1.0), vec2(1.0), greaterThanEqual(n.xy, vec2(0.0)));
}

vec3 oct_to_normal(vec2 e) {
	vec3 v = vec3(e, 1.0 - abs(e.x) - abs(e.y));
	float t = max(-v.z, 0.0);
	v.xy += mix(vec2(t), vec2(-t), greaterThanEqual(v.xy, vec2(0.0)));
	return normalize(v);
}

#ifdef MODE_TILES
// One bit for each of 128 groups of lights.
layout(set = PASS_SET, binding = 3) uniform usampler2D source_hits; // Four texels per tile: the lights whose rays arrived.
layout(set = PASS_SET, binding = 4) uniform usampler2D source_seen;
layout(rgba32ui, set = PASS_SET, binding = 5) uniform restrict writeonly uimage2D output_seen;

uint hash(uint p_value) {
	p_value = (p_value ^ 61u) ^ (p_value >> 16u);
	p_value *= 9u;
	p_value ^= p_value >> 4u;
	p_value *= 0x27d4eb2du;
	return p_value ^ (p_value >> 15u);
}

void main() {
	ivec2 tile = ivec2(gl_GlobalInvocationID.xy);
	ivec2 tiles = textureSize(source_seen, 0);
	if (any(greaterThanEqual(tile, tiles))) {
		return;
	}
	uvec4 seen = uvec4(0u);
	ivec2 pixel = min(tile * TILE_SIZE + TILE_SIZE / 2, params.size - 1);
	float depth = texelFetch(source_depth, pixel, 0).x;
	if (params.history_valid && depth > 0.0) {
		vec4 prev_clip = params.prev_projection * (params.view_to_prev_view * vec4(compute_view_pos(pixel, depth), 1.0));
		ivec2 prev_tile = ivec2(floor((prev_clip.xy / prev_clip.w * 0.5 + 0.5) * vec2(params.size) / float(TILE_SIZE)));
		if (prev_clip.w > 0.0) {
			for (int i = 0; i < 9; i++) {
				ivec2 source = prev_tile + ivec2(i % 3, i / 3) - 1;
				if (any(lessThan(source, ivec2(0))) || any(greaterThanEqual(source, tiles))) {
					continue;
				}
				for (int j = 0; j < 4; j++) {
					seen[j] |= texelFetch(source_hits, ivec2(source.x * 4 + j, source.y), 0).x;
				}
				if (i == 4) {
					// Lights that no longer arrive are forgotten, each with a chance of 1 in 16 per frame.
					uint seed = hash(uint(tile.x) + (uint(tile.y) << 12u) + hash(params.frame));
					uvec4 forget = uvec4(0xFFFFFFFFu);
					for (int j = 0; j < 4; j++) {
						uvec4 random;
						for (int k = 0; k < 4; k++) {
							seed = hash(seed + 0x9e3779b9u);
							random[k] = seed;
						}
						forget &= random;
					}
					seen |= texelFetch(source_seen, source, 0) & ~forget;
				}
			}
		}
	}
	imageStore(output_seen, tile, seen);
}
#endif // MODE_TILES

#ifdef MODE_TRACE
#include "../area_lights_inc.glsl"
#include "../light_data_inc.glsl"

layout(set = PASS_SET, binding = 3, std430) restrict readonly buffer OmniLights {
	LightData data[];
}
omni_lights;

layout(set = PASS_SET, binding = 4, std430) restrict readonly buffer SpotLights {
	LightData data[];
}
spot_lights;

layout(set = PASS_SET, binding = 5, std430) restrict readonly buffer AreaLights {
	LightData data[];
}
area_lights;

layout(set = PASS_SET, binding = 6, std430) restrict readonly buffer ClusterBuffer {
	uint data[];
}
cluster_buffer;

layout(set = PASS_SET, binding = 7) uniform sampler2D ltc_lut1;
layout(set = PASS_SET, binding = 8) uniform sampler2D ltc_lut2;
layout(set = PASS_SET, binding = 9) uniform texture2D area_light_atlas;
layout(set = PASS_SET, binding = 10) uniform texture2D projector_atlas;
layout(set = PASS_SET, binding = 11) uniform sampler linear_mipmaps_clamp;

layout(set = PASS_SET, binding = 12) uniform usampler2D source_seen;
layout(r32ui, set = PASS_SET, binding = 13) uniform restrict uimage2D output_hits;
layout(rgba16f, set = PASS_SET, binding = 14) uniform restrict writeonly image2D output_unshadowed_diffuse; // Without albedo.
layout(rgba16f, set = PASS_SET, binding = 15) uniform restrict writeonly image2D output_unshadowed_specular; // Without Fresnel, a: the mean Fresnel weight of f90.
layout(rgba16f, set = PASS_SET, binding = 16) uniform restrict writeonly image2D output_diffuse; // Shadowed / unshadowed, a: the same for materials with a light model of their own.
layout(rgba16f, set = PASS_SET, binding = 17) uniform restrict writeonly image2D output_specular; // Shadowed / unshadowed.
layout(rgba16f, set = PASS_SET, binding = 18) uniform restrict writeonly image2D output_unshadowed_lambert; // As the diffuse light, for materials with the Lambert model.

#define LIGHT_OMNI 0u
#define LIGHT_SPOT 1u
#define LIGHT_AREA 2u
#define LIGHT_INDEX_MASK 0xFFFFFFu
#define LIGHT_TYPE_SHIFT 24u

// Lights to pick from. If more reach a pixel, they share these: each holds one of its lights, chosen by weight.
#define MAX_CANDIDATES 32u
// How likely lights that did not reach the tile lately are picked, relative to those that did.
#define UNSEEN_WEIGHT 0.1
// Lights behind a surface matter to leaves and other materials that let light through. The pass cannot tell where these are.
#define BACK_LIGHT_WEIGHT 0.05
#define MAX_RATIO 16.0

struct Surface {
	vec3 position; // All in view space.
	vec3 normal;
	vec3 view;
	float roughness;
};

struct Contribution {
	vec3 diffuse; // Burley.
	vec3 lambert;
	vec3 specular; // Without Fresnel.
	float fresnel; // Weight of f90 against f0.
	float any_side; // Brightness without regard to the surface's orientation.
};

// Copied by value, the light data does not depend on its type.
LightData fetch_light(uint p_light) {
	uint index = p_light & LIGHT_INDEX_MASK;
	uint type = p_light >> LIGHT_TYPE_SHIFT;
	if (type == LIGHT_OMNI) {
		return omni_lights.data[index];
	} else if (type == LIGHT_SPOT) {
		return spot_lights.data[index];
	}
	return area_lights.data[index];
}

// The functions below follow scene_forward_lights_inc.glsl, with the Burley and GGX models.

float get_omni_attenuation(float p_distance, float p_inv_range, float p_decay) {
	float nd = p_distance * p_inv_range;
	nd *= nd;
	nd *= nd; // nd^4
	nd = max(1.0 - nd, 0.0);
	nd *= nd; // nd^2
	return nd * pow(max(p_distance, 0.0001), -p_decay);
}

float schlick_fresnel(float u) {
	float m = 1.0 - u;
	float m2 = m * m;
	return m2 * m2 * m;
}

Contribution punctual_contribution(Surface s, vec3 L, float A, vec3 p_color, float p_attenuation, float p_specular_amount) {
	Contribution c;
	float n_dot_l = clamp(A + dot(s.normal, L), 0.0, 1.0);
	float n_dot_v = max(dot(s.normal, s.view), 1e-4);
	vec3 H = normalize(s.view + L);
	float n_dot_h = clamp(A + dot(s.normal, H), 0.0, 1.0);
	float l_dot_h = clamp(A + dot(L, H), 0.0, 1.0);

	float fd90_minus_1 = 2.0 * l_dot_h * l_dot_h * s.roughness - 0.5;
	float fd_v = 1.0 + fd90_minus_1 * schlick_fresnel(n_dot_v);
	float fd_l = 1.0 + fd90_minus_1 * schlick_fresnel(n_dot_l);
	c.lambert = p_color * (n_dot_l * p_attenuation / M_PI);
	c.diffuse = c.lambert * (fd_v * fd_l);

	float specular = 0.0;
	if (s.roughness > 0.0) {
		float alpha = s.roughness * s.roughness;
		float a = n_dot_h * alpha;
		float k = alpha / (1.0 - n_dot_h * n_dot_h + a * a);
		float D = min(k * k / M_PI, MAX_HALF_FLOAT);
		float G = min(0.5 / mix(2.0 * n_dot_l * n_dot_v, n_dot_l + n_dot_v, alpha), MAX_HALF_FLOAT);
		specular = n_dot_l > 0.0 ? n_dot_l * D * G : 0.0;
	}
	c.specular = p_color * (specular * p_attenuation * p_specular_amount);
	c.fresnel = schlick_fresnel(l_dot_h);
	c.any_side = luminance(p_color) * p_attenuation / M_PI;
	return c;
}

vec3 sample_projector(vec2 p_uv) {
	vec4 projected = textureLod(sampler2D(projector_atlas, linear_mipmaps_clamp), p_uv, 0.0);
	return projected.rgb * projected.a;
}

Contribution light_contribution(LightData p_light, uint p_type, Surface s) {
	Contribution none = Contribution(vec3(0.0), vec3(0.0), vec3(0.0), 0.0, 0.0);

	if (p_type == LIGHT_AREA) {
		vec3 to_vertex = s.position - p_light.position;
		float a_len = length(p_light.area_width);
		float b_len = length(p_light.area_height);
		if (a_len < 3e-4 || b_len < 3e-4 || dot(p_light.direction, to_vertex) <= 0.0) {
			return none;
		}
		vec3 local = vec3(dot(to_vertex, p_light.area_width / a_len), dot(to_vertex, p_light.area_height / b_len), dot(to_vertex, -p_light.direction));
		vec3 closest = vec3(clamp(local.xy, -0.5 * vec2(a_len, b_len), 0.5 * vec2(a_len, b_len)), 0.0);
		float light_distance = length(closest - local);
		float attenuation = get_omni_attenuation(light_distance, p_light.inv_radius, p_light.attenuation) * light_distance * light_distance;
		if (attenuation <= 0.0) {
			return none;
		}

		vec3 half_width = p_light.area_width * 0.5;
		vec3 half_height = p_light.area_height * 0.5;
		vec3 points[4];
		points[0] = -half_width - half_height - to_vertex;
		points[1] = half_width - half_height - to_vertex;
		points[2] = half_width + half_height - to_vertex;
		points[3] = -half_width + half_height - to_vertex;

		float diffuse;
		vec3 diffuse_color;
		ltc_evaluate(s.normal, s.view, mat3(1.0), points, p_light.projector_rect, p_light.cone_angle, area_light_atlas, linear_mipmaps_clamp, diffuse, diffuse_color);
		float specular;
		vec3 specular_color;
		vec2 fresnel;
		ltc_evaluate_specular(s.normal, s.view, s.roughness, points, p_light.projector_rect, p_light.cone_angle, area_light_atlas, linear_mipmaps_clamp, ltc_lut1, ltc_lut2, specular, fresnel, specular_color);
		fresnel = max(fresnel, vec2(0.0));

		Contribution c;
		c.diffuse = diffuse_color * p_light.color * (diffuse * attenuation);
		c.lambert = c.diffuse; // Area lights do not tell them apart.
		c.specular = specular_color * p_light.color * (specular * fresnel.x * attenuation * p_light.specular_amount);
		c.fresnel = fresnel.y / max(fresnel.x, 1e-4);
		c.any_side = luminance(p_light.color) * attenuation * quad_solid_angle(points) / M_TAU;
		return c;
	}

	vec3 to_light = p_light.position - s.position;
	float light_distance = length(to_light);
	vec3 L = to_light / light_distance;
	float attenuation = get_omni_attenuation(light_distance, p_light.inv_radius, p_light.attenuation);
	if (p_type == LIGHT_SPOT) {
		float scos = max(dot(-L, p_light.direction), p_light.cone_angle);
		float spot_rim = max(1e-4, (1.0 - scos) / (1.0 - p_light.cone_angle));
		attenuation *= 1.0 - pow(spot_rim, p_light.cone_attenuation);
	}
	if (attenuation <= 0.0) {
		return none;
	}

	float size = 0.0;
	if (p_light.size > 0.0) {
		float t = p_light.size / max(0.001, light_distance);
		size = max(1.0 - 1.0 / sqrt(1.0 + t * t), 0.0);
	}

	vec3 color = p_light.color;
	if (p_light.projector_rect != vec4(0.0)) {
		vec4 rect = p_light.projector_rect;
		if (p_type == LIGHT_OMNI) {
			vec3 local = normalize((p_light.shadow_matrix * vec4(s.position, 1.0)).xyz);
			if (local.z >= 0.0) {
				rect.y += rect.w;
			}
			vec2 uv = (local.xy / (1.0 + abs(local.z)) * 0.5 + 0.5) * rect.zw;
			vec2 texel_size = 1.0 / vec2(textureSize(sampler2D(projector_atlas, linear_mipmaps_clamp), 0));
			color *= sample_projector(rect.xy + clamp(uv, texel_size * 0.5, rect.zw - texel_size * 0.5));
		} else {
			vec4 splane = p_light.shadow_matrix * vec4(s.position, 1.0);
			color *= sample_projector(rect.xy + splane.xy / splane.w * rect.zw);
		}
	}
	return punctual_contribution(s, L, size, color, attenuation, p_light.specular_amount);
}

// A random point on the light, in view space.
vec3 light_point(LightData p_light, uint p_type, vec3 p_position, vec2 p_random) {
	if (p_type == LIGHT_AREA) {
		return p_light.position + p_light.area_width * (p_random.x - 0.5) + p_light.area_height * (p_random.y - 0.5);
	}
	if (p_light.size <= 0.0) {
		return p_light.position;
	}
	vec3 dir = normalize(p_light.position - p_position);
	vec3 tangent = normalize(cross(abs(dir.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0), dir));
	vec3 bitangent = cross(dir, tangent);
	float radius = sqrt(p_random.x) * p_light.size * (p_type == LIGHT_SPOT ? 0.5 : 1.0); // As the shadow maps' penumbrae.
	float angle = p_random.y * M_TAU;
	return p_light.position + (tangent * cos(angle) + bitangent * sin(angle)) * radius;
}

void cluster_get_item_range(uint p_offset, out uint item_min, out uint item_max, out uint item_from, out uint item_to) {
	uint item_min_max = cluster_buffer.data[p_offset];
	item_min = item_min_max & 0xFFFFu;
	item_max = item_min_max >> 16;

	item_from = item_min >> 5;
	item_to = (item_max == 0) ? 0 : ((item_max - 1) >> 5) + 1; // Side effect of how it is stored, as item_max 0 means no elements.
}

uint cluster_get_range_clip_mask(uint i, uint z_min, uint z_max) {
	int local_min = clamp(int(z_min) - int(i) * 32, 0, 31);
	int mask_width = min(int(z_max) - int(z_min), 32 - local_min);
	return bitfieldInsert(uint(0), uint(0xFFFFFFFF), local_min, mask_width);
}

// The part of params.max_cluster_element_count_div_32 words of a light type that the pixel's depth slice uses.
uint cluster_word(uint p_offset, uint p_word, uint p_item_min, uint p_item_max) {
	return cluster_buffer.data[p_offset + p_word] & cluster_get_range_clip_mask(p_word, p_item_min, p_item_max);
}

vec3 safe_ratio(vec3 p_shadowed, vec3 p_unshadowed) {
	return mix(vec3(1.0), min(p_shadowed / max(p_unshadowed, vec3(1e-10)), vec3(MAX_RATIO)), greaterThan(p_unshadowed, vec3(1e-10)));
}

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}

	float depth = texelFetch(source_depth, pixel, 0).x;
	vec4 normal_roughness = texelFetch(source_normal_roughness, pixel, 0);
	if (depth == 0.0) {
		imageStore(output_unshadowed_diffuse, pixel, vec4(0.0));
		imageStore(output_unshadowed_lambert, pixel, vec4(0.0));
		imageStore(output_unshadowed_specular, pixel, vec4(0.0));
		imageStore(output_diffuse, pixel, vec4(1.0, 1.0, 1.0, NO_SURFACE));
		imageStore(output_specular, pixel, vec4(1.0));
		return;
	}

	Surface s;
	s.position = compute_view_pos(pixel, depth);
	s.normal = normalize(normal_roughness.xyz * 2.0 - 1.0);
	s.view = normalize(-s.position); // Also if orthogonal, as in the scene shader.
	s.roughness = (normal_roughness.w > 0.5 ? 1.0 - normal_roughness.w : normal_roughness.w) / (127.0 / 255.0);

	uvec2 cluster_pos = uvec2(pixel) >> params.cluster_shift;
	uint cluster_offset = (params.cluster_width * cluster_pos.y + cluster_pos.x) * (params.max_cluster_element_count_div_32 + 32u);
	uint cluster_z = uint(clamp((-s.position.z / params.z_far) * 32.0, 0.0, 31.0));

	// Never true. Mesa's software Vulkan driver crashes if a buffer is first read inside a loop.
	if (omni_lights.data[0].inv_radius + spot_lights.data[0].inv_radius + area_lights.data[0].inv_radius + float(cluster_buffer.data[cluster_offset]) == -123.0) {
		return;
	}
	// The R4 low discrepancy sequence, from a starting point of its own for every pixel.
	vec4 random = vec4(gradient_noise(vec2(pixel)), gradient_noise(vec2(pixel.yx) + 47.0), gradient_noise(vec2(pixel) + 113.0), gradient_noise(vec2(pixel.yx) + 191.0));
	random = fract(random + float(params.frame) * vec4(0.8566748839, 0.7338918566, 0.6287067210, 0.5385972572));

	uvec4 seen = texelFetch(source_seen, pixel / TILE_SIZE, 0);

	uint candidates[MAX_CANDIDATES];
	vec2 weights[MAX_CANDIDATES]; // x: diffuse, y: specular. Of all lights that share the candidate.
	float shares[MAX_CANDIDATES]; // The chosen light's part of the weight.
	uint candidate_count = 0u;
	vec2 weight_sum = vec2(0.0);

	vec3 unshadowed_diffuse = vec3(0.0);
	vec3 unshadowed_lambert = vec3(0.0);
	vec3 unshadowed_specular = vec3(0.0);
	float unshadowed_any_side = 0.0;
	float fresnel_sum = 0.0;
	// What arrives whatever the rays say: lights without shadows, or with some transparency to them.
	vec3 diffuse = vec3(0.0);
	vec3 specular = vec3(0.0);
	float any_side = 0.0;

	for (uint type = 0u; type < 3u; type++) {
		uint offset = cluster_offset + params.cluster_type_size * type;
		uint item_min, item_max, item_from, item_to;
		cluster_get_item_range(offset + params.max_cluster_element_count_div_32 + cluster_z, item_min, item_max, item_from, item_to);
		for (uint i = item_from; i < item_to; i++) {
			uint mask = cluster_word(offset, i, item_min, item_max);
			while (mask != 0u) {
				uint bit = uint(findLSB(mask));
				mask &= mask - 1u;

				uint id = (32u * i + bit) | (type << LIGHT_TYPE_SHIFT);
				LightData light = fetch_light(id);
				if (light.sampled_id == 0u) {
					continue; // The scene shader adds it.
				}
				Contribution c = light_contribution(light, type, s);
				if (c.any_side <= 0.0) {
					continue;
				}

				unshadowed_diffuse += c.diffuse;
				unshadowed_lambert += c.lambert;
				unshadowed_specular += c.specular;
				unshadowed_any_side += c.any_side;
				float specular_weight = (c.specular.r + c.specular.g + c.specular.b) / 3.0;
				fresnel_sum += specular_weight * c.fresnel;

				float certain = 1.0 - light.traced_shadow_opacity;
				diffuse += c.diffuse * certain;
				specular += c.specular * certain;
				any_side += c.any_side * certain;

				if (light.traced_shadow_opacity > 0.001) {
					// The mean of the channels instead of the luminance: blue lights would be too noisy.
					vec2 weight = vec2((c.diffuse.r + c.diffuse.g + c.diffuse.b) / 3.0 + c.any_side * BACK_LIGHT_WEIGHT, specular_weight);
					uint group = light.sampled_id & 127u;
					weight *= light.traced_shadow_opacity * ((seen[group >> 5u] & (1u << (group & 31u))) != 0u ? 1.0 : UNSEEN_WEIGHT);
					uint slot = candidate_count % MAX_CANDIDATES;
					if (candidate_count < MAX_CANDIDATES) {
						candidates[slot] = id;
						weights[slot] = weight;
						shares[slot] = 1.0;
					} else {
						weights[slot] += weight;
						float share = (weight.x + weight.y) / max(weights[slot].x + weights[slot].y, 1e-20);
						if (fract(random.w + float(candidate_count) * 0.6180339887) < share) {
							candidates[slot] = id;
							shares[slot] = share;
						} else {
							shares[slot] *= 1.0 - share;
						}
					}
					candidate_count++;
					weight_sum += weight;
				}
			}
		}
	}

	candidate_count = min(candidate_count, MAX_CANDIDATES);
	if (candidate_count > 0u && weight_sum.x > 0.0) {
		vec3 geometric_normal = compute_geometric_normal(pixel, depth, s.position, s.normal);
		vec3 world_position = (params.cam_to_world * vec4(s.position, 1.0)).xyz;
		vec3 bias = normalize(mat3(params.cam_to_world) * geometric_normal) * ray_origin_bias(s.position, world_position);

		// A share of the rays goes by the highlights, more if they are bright. Because of the mix, one ray adds no more than
		// 1 / share to the ratio of either.
		float specular_share = weight_sum.y > 0.0 ? clamp(weight_sum.y * 0.04 / (weight_sum.y * 0.04 + weight_sum.x * 0.3), 0.1, 0.5) : 0.0;
		vec2 to_probability = vec2(1.0 - specular_share, specular_share) / max(weight_sum, vec2(1e-20));

		uint candidate = 0u;
		float probability = dot(weights[0], to_probability);
		float cumulative = probability;
		for (uint i = 0u; i < params.samples; i++) {
			// Stratified: the picks are spread evenly over the lights.
			float target = (float(i) + random.x) / float(params.samples);
			while (cumulative < target && candidate + 1u < candidate_count) {
				candidate++;
				probability = dot(weights[candidate], to_probability);
				cumulative += probability;
			}
			if (probability <= 0.0) {
				continue;
			}

			uint id = candidates[candidate];
			uint type = id >> LIGHT_TYPE_SHIFT;
			LightData light = fetch_light(id);
			vec2 point_random = fract(random.yz + float(i) * vec2(0.7548776662, 0.5698402910));
			vec3 target_position = (params.cam_to_world * vec4(light_point(light, type, s.position, point_random), 1.0)).xyz;

			// Towards the light's side: what shines through a leaf must not be blocked by the leaf itself.
			vec3 origin = world_position + bias * (dot(target_position - world_position, bias) < 0.0 ? -1.0 : 1.0);
			vec3 ray = target_position - origin;
			float ray_length = length(ray);
			// Ends short of the light, as shadow maps start a bit away from it: lamps often have a mesh around them.
			if (ray_length > 0.03 && !rt_visible_from_light(origin, ray / ray_length, ray_length - 0.025)) {
				continue;
			}

			uint group = light.sampled_id & 127u;
			imageAtomicOr(output_hits, ivec2((pixel.x / TILE_SIZE) * 4 + int(group >> 5u), pixel.y / TILE_SIZE), 1u << (group & 31u));

			Contribution c = light_contribution(light, type, s);
			float weight = light.traced_shadow_opacity / (probability * shares[candidate] * float(params.samples));
			diffuse += c.diffuse * weight;
			specular += c.specular * weight;
			any_side += c.any_side * weight;
		}
	}

	float specular_total = (unshadowed_specular.r + unshadowed_specular.g + unshadowed_specular.b) / 3.0;
	imageStore(output_unshadowed_diffuse, pixel, vec4(min(unshadowed_diffuse, vec3(MAX_HALF_FLOAT)), 1.0));
	imageStore(output_unshadowed_lambert, pixel, vec4(min(unshadowed_lambert, vec3(MAX_HALF_FLOAT)), 1.0));
	imageStore(output_unshadowed_specular, pixel, vec4(min(unshadowed_specular, vec3(MAX_HALF_FLOAT)), specular_total > 0.0 ? fresnel_sum / specular_total : 0.0));
	imageStore(output_diffuse, pixel, vec4(safe_ratio(diffuse, unshadowed_diffuse), safe_ratio(vec3(any_side), vec3(unshadowed_any_side)).x));
	imageStore(output_specular, pixel, vec4(safe_ratio(specular, unshadowed_specular), 0.0));
}
#endif // MODE_TRACE

#ifdef MODE_TEMPORAL
layout(set = PASS_SET, binding = 3) uniform sampler2D source_diffuse;
layout(set = PASS_SET, binding = 4) uniform sampler2D source_specular;
layout(set = PASS_SET, binding = 5) uniform sampler2D source_prev_diffuse;
layout(set = PASS_SET, binding = 6) uniform sampler2D source_prev_specular;
layout(set = PASS_SET, binding = 7) uniform sampler2D source_prev_guide;
layout(rgba16f, set = PASS_SET, binding = 8) uniform restrict writeonly image2D output_diffuse;
layout(rgba16f, set = PASS_SET, binding = 9) uniform restrict writeonly image2D output_specular; // a: mean square of the diffuse ratio's luminance.
layout(rgba16f, set = PASS_SET, binding = 10) uniform restrict writeonly image2D output_guide; // Linear depth, frames, octahedral world space normal.
layout(rgba16f, set = PASS_SET, binding = 11) uniform restrict writeonly image2D output_filter_diffuse;
layout(rgba16f, set = PASS_SET, binding = 12) uniform restrict writeonly image2D output_filter_specular; // a: variance of the diffuse ratio's luminance.

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
	vec4 diffuse = texelFetch(source_diffuse, pixel, 0);
	vec3 specular = texelFetch(source_specular, pixel, 0).rgb;
	if (diffuse.a == NO_SURFACE) {
		imageStore(output_diffuse, pixel, diffuse);
		imageStore(output_specular, pixel, vec4(1.0));
		imageStore(output_guide, pixel, vec4(0.0));
		imageStore(output_filter_diffuse, pixel, diffuse);
		imageStore(output_filter_specular, pixel, vec4(1.0, 1.0, 1.0, 0.0));
		return;
	}

	float depth = texelFetch(source_depth, pixel, 0).x;
	vec3 view_pos = compute_view_pos(pixel, depth);
	vec3 normal = compute_geometric_normal(pixel, depth, view_pos, fetch_normal(pixel));
	vec3 world_normal = normalize(mat3(params.cam_to_world) * normal);
	float pixel_size = pixel_size_at(view_pos);

	// By position and not by motion vectors, like the sun's shadows: light stays where it is when its receiver moves.
	vec4 history_diffuse = vec4(0.0);
	vec4 history_specular = vec4(0.0);
	float history_frames = 0.0;
	ivec2 history_ofs = ivec2(0);
	if (params.history_valid) {
		vec4 prev_view_pos = params.view_to_prev_view * vec4(view_pos, 1.0);
		vec4 prev_clip = params.prev_projection * prev_view_pos;
		if (prev_clip.w > 0.0) {
			vec2 prev_pos = (prev_clip.xy / prev_clip.w * 0.5 + 0.5) * vec2(params.size) - 0.5;
			vec3 view_dir = params.orthogonal ? vec3(0.0, 0.0, 1.0) : normalize(-view_pos);
			float tolerance = -view_pos.z * 0.005 + 2.0 * pixel_size / max(abs(dot(normal, view_dir)), 0.05);
			ivec2 base = ivec2(floor(prev_pos));
			vec2 f = prev_pos - vec2(base);
			float weight_sum = 0.0;
			for (int i = 0; i < 4; i++) {
				ivec2 ofs = ivec2(i & 1, i >> 1);
				ivec2 tap = base + ofs;
				if (any(lessThan(tap, ivec2(0))) || any(greaterThanEqual(tap, params.size))) {
					continue;
				}
				vec4 guide = texelFetch(source_prev_guide, tap, 0);
				if (guide.y == 0.0 || abs(guide.x + prev_view_pos.z) > tolerance || dot(oct_to_normal(guide.zw), world_normal) < 0.8) {
					continue;
				}
				vec2 w = mix(1.0 - f, f, vec2(ofs));
				float weight = w.x * w.y;
				history_diffuse += texelFetch(source_prev_diffuse, tap, 0) * weight;
				history_specular += texelFetch(source_prev_specular, tap, 0) * weight;
				history_frames += guide.y * weight;
				weight_sum += weight;
			}
			if (weight_sum > 0.01) {
				history_diffuse /= weight_sum;
				history_specular /= weight_sum;
				history_frames /= weight_sum;
				history_ofs = ivec2(round(prev_pos)) - pixel;
			} else {
				history_frames = 0.0;
			}
		}
	}

	// What this frame's rays say about the surface around the pixel.
	float weight_sum = 0.0;
	vec4 mean = vec4(0.0);
	vec4 mean_square = vec4(0.0);
	vec3 specular_mean = vec3(0.0);
	vec3 specular_mean_square = vec3(0.0);
	float history_weight_sum = 0.0;
	float history_mean = 0.0;
	float history_current_mean = 0.0;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			ivec2 tap = pixel + ivec2(x, y);
			if (any(lessThan(tap, ivec2(0))) || any(greaterThanEqual(tap, params.size))) {
				continue;
			}
			vec4 value = texelFetch(source_diffuse, tap, 0);
			if (value.a == NO_SURFACE) {
				continue;
			}
			float weight = surface_weight(view_pos, normal, fetch_view_pos(tap), pixel_size);
			vec3 specular_value = texelFetch(source_specular, tap, 0).rgb;
			weight_sum += weight;
			mean += value * weight;
			mean_square += value * value * weight;
			specular_mean += specular_value * weight;
			specular_mean_square += specular_value * specular_value * weight;

			ivec2 prev_tap = tap + history_ofs;
			if (history_frames > 0.0 && all(greaterThanEqual(prev_tap, ivec2(0))) && all(lessThan(prev_tap, params.size))) {
				vec4 prev_value = texelFetch(source_prev_diffuse, prev_tap, 0);
				if (prev_value.a != NO_SURFACE) {
					history_weight_sum += weight;
					history_mean += luminance(prev_value.rgb) * weight;
					history_current_mean += luminance(value.rgb) * weight;
				}
			}
		}
	}
	mean /= weight_sum; // At least 1.0: the pixel itself.
	specular_mean /= weight_sum;
	vec4 deviation = sqrt(max(mean_square / weight_sum - mean * mean, vec4(0.0)));
	vec3 specular_deviation = sqrt(max(specular_mean_square / weight_sum - specular_mean * specular_mean, vec3(0.0)));

	float value = luminance(diffuse.rgb);
	float frames = 1.0;
	float square = value * value;
	if (history_frames > 0.0) {
		frames = history_frames;
		if (history_weight_sum > 0.0) {
			// Both cover the same pixels. If they differ by more than the noise of this frame's rays, the light changed.
			float expected = luminance(deviation.rgb) / sqrt(history_weight_sum) + 0.03;
			float difference = abs(history_mean - history_current_mean) / history_weight_sum;
			frames *= 1.0 - smoothstep(2.0, 4.0, difference / expected);
		}
		frames = min(frames + 1.0, MAX_FRAMES);

		// The history has to be plausible here, with room for what so few rays can miss.
		vec4 range = deviation * 1.5 + 1.0 / weight_sum;
		vec3 specular_range = specular_deviation * 1.5 + 1.0 / weight_sum;
		history_diffuse = clamp(history_diffuse, mean - range, mean + range);
		history_specular.rgb = clamp(history_specular.rgb, specular_mean - specular_range, specular_mean + specular_range);

		diffuse = mix(history_diffuse, diffuse, 1.0 / frames);
		specular = mix(history_specular.rgb, specular, 1.0 / frames);
		square = mix(history_specular.a, square, 1.0 / frames);
	}

	imageStore(output_diffuse, pixel, diffuse);
	imageStore(output_specular, pixel, vec4(specular, square));
	imageStore(output_guide, pixel, vec4(min(-view_pos.z, MAX_HALF_FLOAT), frames, normal_to_oct(world_normal)));

	// The noise left in the mean of these frames. With few of them, the surroundings are the better judge.
	float current = luminance(diffuse.rgb);
	float temporal_variance = max(square - current * current, 0.0);
	float spatial_variance = luminance(deviation.rgb);
	spatial_variance *= spatial_variance;
	float variance = mix(spatial_variance, temporal_variance, smoothstep(4.0, 12.0, frames)) / frames;
	imageStore(output_filter_diffuse, pixel, diffuse);
	imageStore(output_filter_specular, pixel, vec4(specular, variance));
}
#endif // MODE_TEMPORAL

#ifdef MODE_FILTER
layout(set = PASS_SET, binding = 3) uniform sampler2D source_diffuse;
layout(set = PASS_SET, binding = 4) uniform sampler2D source_specular;
layout(rgba16f, set = PASS_SET, binding = 5) uniform restrict writeonly image2D output_diffuse;
layout(rgba16f, set = PASS_SET, binding = 6) uniform restrict writeonly image2D output_specular;

layout(push_constant, std430) uniform PushConstant {
	int step_size;
	uint pad0;
	uint pad1;
	uint pad2;
}
push_constant;

// An edge-avoiding a-trous wavelet filter guided by the variance (Schied et al. 2017, "Spatiotemporal Variance-Guided
// Filtering"). Where the accumulated result is free of noise, it leaves it as it is.
void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
	vec4 center_diffuse = texelFetch(source_diffuse, pixel, 0);
	vec4 center_specular = texelFetch(source_specular, pixel, 0);
	if (center_diffuse.a == NO_SURFACE) {
		imageStore(output_diffuse, pixel, center_diffuse);
		imageStore(output_specular, pixel, center_specular);
		return;
	}

	float depth = texelFetch(source_depth, pixel, 0).x;
	vec3 view_pos = compute_view_pos(pixel, depth);
	vec3 shading_normal = fetch_normal(pixel);
	vec3 normal = compute_geometric_normal(pixel, depth, view_pos, shading_normal);
	float pixel_size = pixel_size_at(view_pos);
	float roughness = texelFetch(source_normal_roughness, pixel, 0).w;
	roughness = (roughness > 0.5 ? 1.0 - roughness : roughness) / (127.0 / 255.0);

	float variance = 0.0;
	float variance_weight = 0.0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			ivec2 tap = clamp(pixel + ivec2(x, y), ivec2(0), params.size - 1);
			float weight = (x == 0 ? 2.0 : 1.0) * (y == 0 ? 2.0 : 1.0);
			variance += texelFetch(source_specular, tap, 0).a * weight;
			variance_weight += weight;
		}
	}
	float deviation = sqrt(max(variance / variance_weight, 0.0));

	float center_value = luminance(center_diffuse.rgb);
	float center_specular_value = luminance(center_specular.rgb);
	// Highlights of smooth surfaces show another light a few pixels on.
	float specular_reach = roughness * 24.0;

	const float KERNEL[3] = float[](3.0 / 8.0, 1.0 / 4.0, 1.0 / 16.0);
	vec4 diffuse_sum = vec4(0.0);
	vec4 specular_sum = vec4(0.0);
	float diffuse_weight_sum = 0.0;
	float specular_weight_sum = 0.0;
	float square_weight_sum = 0.0;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			ivec2 ofs = ivec2(x, y) * push_constant.step_size;
			ivec2 tap = pixel + ofs;
			if (any(lessThan(tap, ivec2(0))) || any(greaterThanEqual(tap, params.size))) {
				continue;
			}
			vec4 diffuse = texelFetch(source_diffuse, tap, 0);
			if (diffuse.a == NO_SURFACE) {
				continue;
			}
			vec4 specular = texelFetch(source_specular, tap, 0);
			float weight = KERNEL[abs(x)] * KERNEL[abs(y)];
			if (ofs != ivec2(0)) {
				weight *= surface_weight(view_pos, normal, fetch_view_pos(tap), pixel_size);
				weight *= smoothstep(0.5, 0.9, dot(shading_normal, fetch_normal(tap)));
			}
			float diffuse_weight = weight * exp(-abs(luminance(diffuse.rgb) - center_value) / (4.0 * deviation + 0.01));
			float specular_weight = weight * exp(-abs(luminance(specular.rgb) - center_specular_value) / (4.0 * deviation + 0.02));
			specular_weight *= exp(-dot(vec2(ofs), vec2(ofs)) / max(specular_reach * specular_reach, 0.25));
			diffuse_sum += diffuse * diffuse_weight;
			diffuse_weight_sum += diffuse_weight;
			square_weight_sum += diffuse_weight * diffuse_weight * specular.a;
			specular_sum += specular * specular_weight;
			specular_weight_sum += specular_weight;
		}
	}
	imageStore(output_diffuse, pixel, diffuse_sum / diffuse_weight_sum);
	imageStore(output_specular, pixel, vec4(specular_sum.rgb / specular_weight_sum, square_weight_sum / (diffuse_weight_sum * diffuse_weight_sum)));
}
#endif // MODE_FILTER

#ifdef MODE_RESOLVE
layout(set = PASS_SET, binding = 3) uniform sampler2D source_diffuse;
layout(set = PASS_SET, binding = 4) uniform sampler2D source_specular;
layout(rgba16f, set = PASS_SET, binding = 5) uniform restrict image2D diffuse_image; // In: unshadowed, out: shadowed.
layout(rgba16f, set = PASS_SET, binding = 6) uniform restrict image2D specular_image;
layout(rgba16f, set = PASS_SET, binding = 7) uniform restrict image2D lambert_image; // Takes the diffuse ratio: the two models differ little in how the lights share the total.

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
	vec4 diffuse_ratio = max(texelFetch(source_diffuse, pixel, 0), vec4(0.0));
	vec3 specular_ratio = max(texelFetch(source_specular, pixel, 0).rgb, vec3(0.0));
	vec4 specular = imageLoad(specular_image, pixel);
	imageStore(diffuse_image, pixel, vec4(imageLoad(diffuse_image, pixel).rgb * diffuse_ratio.rgb, min(diffuse_ratio.a, 1.0)));
	imageStore(lambert_image, pixel, vec4(imageLoad(lambert_image, pixel).rgb * diffuse_ratio.rgb, 1.0));
	imageStore(specular_image, pixel, vec4(specular.rgb * specular_ratio, specular.a));
}
#endif // MODE_RESOLVE
