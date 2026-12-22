#[compute]

#version 460

#VERSION_DEFINES

#ifdef MODE_TRACE
#extension GL_EXT_ray_query : require
#endif

// Ray traced shadows of the directional light, in three passes over the depth and normal prepass:
//
// MODE_TRACE     One ray per pixel towards a random point of the sun's disc. Writes visibility and blocker distance.
// MODE_TEMPORAL  Reprojects the previous frames' result, rejects or clamps what no longer fits, and accumulates.
// MODE_FILTER    Blurs along the surface by a fraction of the local penumbra's width.
//
// A sun without angular size is noise free with one ray, so only MODE_TRACE runs and its output is used directly.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#ifdef MODE_TRACE
#define RT_SCENE_SET 0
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

	vec4 sun_direction; // xyz: world space, towards the sun, w: tangent of its angular radius.
	vec4 sun_direction_view;

	ivec2 size;
	uint frame;
	bool orthogonal;

	float pixel_size; // World size of a pixel: at distance 1.0, or everywhere if orthogonal.
	float lod_threshold; // In pixels.
	bool history_valid;
	uint pad;
}
params;

// The traced shadow is (visibility, blocker distance). The blocker distance is 0.0 where the ray escaped, and this
// for pixels that have no shadow to compute (the sky).
#define NO_SHADOW -1.0

#ifdef MODE_TRACE
layout(rg16f, set = PASS_SET, binding = 3) uniform restrict writeonly image2D output_image;
#endif

#ifdef MODE_TEMPORAL
layout(set = PASS_SET, binding = 3) uniform sampler2D source_shadow;
layout(set = PASS_SET, binding = 4) uniform sampler2D source_history;
layout(rgba16f, set = PASS_SET, binding = 5) uniform restrict writeonly image2D output_image; // Visibility, blocker distance, linear depth, frames (negative if facing away from the sun).
#endif

#ifdef MODE_FILTER
layout(set = PASS_SET, binding = 3) uniform sampler2D source_shadow; // The output of MODE_TEMPORAL.
layout(r8, set = PASS_SET, binding = 4) uniform restrict writeonly image2D output_image;
#endif

#define M_TAU 6.28318530718
#define MAX_HALF_FLOAT 65000.0

// Interleaved gradient noise, as the shadow map filters use it.
float gradient_noise(vec2 p_pos) {
	return fract(52.9829189 * fract(dot(p_pos, vec2(0.06711056, 0.00583715))));
}

vec3 compute_view_pos(ivec2 p_pixel, float p_depth) {
	vec4 pos = params.inv_projection * vec4((vec2(p_pixel) + 0.5) / vec2(params.size) * 2.0 - 1.0, p_depth, 1.0);
	return pos.xyz / pos.w;
}

vec3 fetch_view_pos(ivec2 p_pixel) {
	return compute_view_pos(p_pixel, texelFetch(source_depth, p_pixel, 0).x);
}

vec3 fetch_normal(ivec2 p_pixel) {
	return normalize(texelFetch(source_normal_roughness, p_pixel, 0).xyz * 2.0 - 1.0);
}

float pixel_size_at(vec3 p_view_pos) {
	return params.orthogonal ? params.pixel_size : params.pixel_size * -p_view_pos.z;
}

// The normal of the surface itself, from the depth buffer. The normal buffer holds normal mapped and smoothed normals,
// which say nothing about where the surface around the pixel lies.
vec3 compute_geometric_normal(ivec2 p_pixel, float p_depth, vec3 p_view_pos, vec3 p_shading_normal) {
	// Raw depth is linear in screen space along a plane. So on each axis, the side whose two pixels extrapolate best to the
	// pixel's own depth is on the same surface. The nearer side in depth would often be the wrong one along creases.
	vec3 axis[2];
	for (int i = 0; i < 2; i++) {
		ivec2 ofs = ivec2(1 - i, i);
		float prev = p_pixel[i] > 1 ? abs(2.0 * texelFetch(source_depth, p_pixel - ofs, 0).x - texelFetch(source_depth, p_pixel - ofs * 2, 0).x - p_depth) : 2.0;
		float next = p_pixel[i] < params.size[i] - 2 ? abs(2.0 * texelFetch(source_depth, p_pixel + ofs, 0).x - texelFetch(source_depth, p_pixel + ofs * 2, 0).x - p_depth) : 2.0;
		axis[i] = prev < next ? p_view_pos - fetch_view_pos(p_pixel - ofs) : fetch_view_pos(p_pixel + ofs) - p_view_pos;
	}
	vec3 normal = cross(axis[0], axis[1]);
	float len = length(normal);
	if (len < 1e-12) {
		return p_shading_normal;
	}
	normal /= len;
	if (dot(normal, params.orthogonal ? vec3(0.0, 0.0, 1.0) : -p_view_pos) < 0.0) {
		normal = -normal;
	}
	// Something thinner than a pixel has no neighbor on its own surface.
	return dot(normal, p_shading_normal) > 0.2 ? normal : p_shading_normal;
}

// How much a neighbor belongs to the same surface: 1.0 on the plane through p_view_pos, 0.0 well above or below it.
float surface_weight(vec3 p_view_pos, vec3 p_normal, vec3 p_neighbor_pos, float p_pixel_size) {
	vec3 ofs = p_neighbor_pos - p_view_pos;
	return 1.0 - smoothstep(0.1, 0.3, abs(dot(ofs, p_normal)) / (length(ofs) + p_pixel_size));
}

#ifdef MODE_TEMPORAL
// The two sides of an edge that the sun only reaches on one never share history: it would darken the lit side.
bool fetch_history(ivec2 p_pixel, float p_expected_depth, float p_tolerance, bool p_facing_away, out vec4 r_value) {
	if (any(lessThan(p_pixel, ivec2(0))) || any(greaterThanEqual(p_pixel, params.size))) {
		return false;
	}
	r_value = texelFetch(source_history, p_pixel, 0);
	bool same_side = (r_value.w < 0.0) == p_facing_away;
	r_value.w = abs(r_value.w);
	return same_side && r_value.y != NO_SHADOW && abs(r_value.z - p_expected_depth) <= p_tolerance;
}

// Samples the history at a pixel position, leaving out what belongs to other surfaces. Returns false if nothing is left.
bool sample_history(vec2 p_pos, float p_expected_depth, float p_tolerance, bool p_facing_away, out vec4 r_history) {
	ivec2 base = ivec2(floor(p_pos));
	vec2 f = p_pos - vec2(base);

	// Catmull-Rom, because the blur of a bilinear filter adds up over the frames of a moving camera.
	vec2 weights[4];
	weights[0] = f * (-0.5 + f * (1.0 - 0.5 * f));
	weights[1] = 1.0 + f * f * (-2.5 + 1.5 * f);
	weights[2] = f * (0.5 + f * (2.0 - 1.5 * f));
	weights[3] = f * f * (-0.5 + 0.5 * f);
	r_history = vec4(0.0);
	bool complete = true;
	for (int i = 0; i < 16 && complete; i++) {
		ivec2 ofs = ivec2(i & 3, i >> 2);
		vec4 value;
		complete = fetch_history(base + ofs - 1, p_expected_depth, p_tolerance * 2.0, p_facing_away, value);
		r_history += value * weights[ofs.x].x * weights[ofs.y].y;
	}
	if (complete) {
		r_history.x = clamp(r_history.x, 0.0, 1.0);
		r_history.y = max(r_history.y, 0.0);
		r_history.w = clamp(r_history.w, 1.0, 32.0);
		return true;
	}

	// At the edges of a surface: bilinear, with the pixels that are on it.
	r_history = vec4(0.0);
	float weight_sum = 0.0;
	for (int i = 0; i < 4; i++) {
		ivec2 ofs = ivec2(i & 1, i >> 1);
		vec4 value;
		if (fetch_history(base + ofs, p_expected_depth, p_tolerance, p_facing_away, value)) {
			vec2 w = mix(1.0 - f, f, vec2(ofs));
			r_history += value * w.x * w.y;
			weight_sum += w.x * w.y;
		}
	}
	r_history /= max(weight_sum, 0.01);
	return weight_sum > 0.01;
}
#endif

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}

	float depth = texelFetch(source_depth, pixel, 0).x;

#ifdef MODE_TRACE
	vec3 shading_normal = fetch_normal(pixel);
	if (depth == 0.0) {
		imageStore(output_image, pixel, vec4(0.0, NO_SHADOW, 0.0, 0.0));
		return;
	}

	vec3 view_pos = compute_view_pos(pixel, depth);
	vec3 normal = compute_geometric_normal(pixel, depth, view_pos, shading_normal);
	vec3 origin = (params.cam_to_world * vec4(view_pos, 1.0)).xyz;

	// Leave the surface. The rasterized mesh LOD may lie as deep below the full detail mesh in the ray tracing scene as the
	// LOD threshold allows, and float positions get coarser away from the world's origin.
	vec3 abs_origin = abs(origin);
	float bias = 0.002 + pixel_size_at(view_pos) * max(params.lod_threshold, 0.25) + 5e-7 * max(abs_origin.x, max(abs_origin.y, abs_origin.z));
	// Towards the sun's side: light that shines through a leaf (backlight, transmittance) must not be blocked by the leaf
	// itself. A ray that starts inside something solid hits its other side.
	float side = dot(normal, params.sun_direction_view.xyz) < 0.0 ? -1.0 : 1.0;
	origin += normalize(mat3(params.cam_to_world) * normal) * bias * side;

	vec3 dir = params.sun_direction.xyz;
	if (params.sun_direction.w > 0.0) {
		// Every pixel walks the R2 low discrepancy sequence from its own starting point, so its samples cover the sun's
		// disc evenly over the frames that are accumulated.
		vec2 xi = vec2(gradient_noise(vec2(pixel)), gradient_noise(vec2(pixel.yx) + 47.0));
		xi = fract(xi + float(params.frame) * vec2(0.7548776662, 0.5698402910));
		vec3 tangent = normalize(cross(abs(dir.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0), dir));
		vec3 bitangent = cross(dir, tangent);
		float radius = sqrt(xi.x) * params.sun_direction.w;
		float angle = xi.y * M_TAU;
		dir = normalize(dir + (tangent * cos(angle) + bitangent * sin(angle)) * radius);
	}

	float blocker = rt_shadow_ray(origin, dir, 1e5, gl_RayFlagsNoneEXT);
	imageStore(output_image, pixel, blocker < 0.0 ? vec4(1.0, 0.0, 0.0, 0.0) : vec4(0.0, clamp(blocker, 1e-3, MAX_HALF_FLOAT), 0.0, 0.0));
#endif

#ifdef MODE_TEMPORAL
	vec2 current = texelFetch(source_shadow, pixel, 0).xy;
	if (current.y == NO_SHADOW) {
		imageStore(output_image, pixel, vec4(0.0, NO_SHADOW, 0.0, 0.0));
		return;
	}

	vec3 view_pos = compute_view_pos(pixel, depth);
	vec3 shading_normal = fetch_normal(pixel);
	vec3 normal = compute_geometric_normal(pixel, depth, view_pos, shading_normal);
	bool facing_away = dot(shading_normal, params.sun_direction_view.xyz) <= 0.0;
	float pixel_size = pixel_size_at(view_pos);

	// Reproject by position, not by motion vectors: a shadow stays where it is in the world when its receiver moves under
	// it. The history of a moving shadow is wrong either way, and is caught below. The jitter of temporal anti-aliasing is
	// left out: following it would resample, and so blur, the history every frame.
	vec4 history = vec4(0.0);
	bool has_history = false;
	ivec2 history_ofs = ivec2(0);
	if (params.history_valid) {
		vec4 prev_view_pos = params.view_to_prev_view * vec4(view_pos, 1.0);
		vec4 prev_clip = params.prev_projection * prev_view_pos;
		if (prev_clip.w > 0.0) {
			vec2 prev_pos = (prev_clip.xy / prev_clip.w * 0.5 + 0.5) * vec2(params.size) - 0.5;
			vec3 view_dir = params.orthogonal ? vec3(0.0, 0.0, 1.0) : normalize(-view_pos);
			float depth_tolerance = -view_pos.z * 0.005 + 2.0 * pixel_size / max(abs(dot(normal, view_dir)), 0.05);
			has_history = sample_history(prev_pos, -prev_view_pos.z, depth_tolerance, facing_away, history);
			history_ofs = ivec2(round(prev_pos)) - pixel;
		}
	}

	// Compare what this frame's rays say about the surface around the pixel with what the history says about it.
	float weight_sum = 0.0;
	float mean = 0.0;
	float history_weight_sum = 0.0;
	float history_mean = 0.0;
	float history_current_mean = 0.0;
	float blocker_weight = 0.0;
	float blocker = 0.0;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			ivec2 neighbor = pixel + ivec2(x, y);
			if (any(lessThan(neighbor, ivec2(0))) || any(greaterThanEqual(neighbor, params.size))) {
				continue;
			}
			vec2 shadow = texelFetch(source_shadow, neighbor, 0).xy;
			if (shadow.y == NO_SHADOW) {
				continue;
			}
			float weight = surface_weight(view_pos, normal, fetch_view_pos(neighbor), pixel_size);
			weight_sum += weight;
			mean += shadow.x * weight;
			if (shadow.y > 0.0) {
				blocker_weight += weight;
				blocker += shadow.y * weight;
			}
			ivec2 prev_neighbor = neighbor + history_ofs;
			if (has_history && all(greaterThanEqual(prev_neighbor, ivec2(0))) && all(lessThan(prev_neighbor, params.size))) {
				vec2 prev_shadow = texelFetch(source_history, prev_neighbor, 0).xy;
				if (prev_shadow.y != NO_SHADOW) {
					history_weight_sum += weight;
					history_mean += prev_shadow.x * weight;
					history_current_mean += shadow.x * weight;
				}
			}
		}
	}
	mean /= weight_sum; // At least 1.0: the pixel itself.
	blocker = blocker_weight > 0.0 ? blocker / blocker_weight : 0.0;

	float visibility = current.x;
	float frames = 1.0;
	if (has_history) {
		frames = history.w;
		if (history_weight_sum > 0.0) {
			// Both means cover the same pixels, so unless the shadow moved they only differ by the noise of this frame's rays,
			// whose size is known: one visibility ray has the deviation sqrt(p * (1 - p)).
			history_mean /= history_weight_sum;
			history_current_mean /= history_weight_sum;
			float deviation = sqrt(max(history_mean * (1.0 - history_mean), 0.0) / history_weight_sum) + 0.5 / history_weight_sum;
			frames *= 1.0 - smoothstep(2.0, 4.0, abs(history_current_mean - history_mean) / deviation);
		}
		frames = min(frames + 1.0, 32.0);

		// Keep the history within what the neighborhood makes plausible. Its deviation covers penumbrae and edges, and the
		// constant the chance that this many rays all missed a faint one.
		float range = 2.0 * sqrt(max(mean * (1.0 - mean), 0.0)) + 1.5 / weight_sum;
		visibility = mix(clamp(history.x, mean - range, mean + range), current.x, 1.0 / frames);
		if (abs(visibility - mean) < 0.01 && (mean < 0.001 || mean > 0.999)) {
			visibility = round(mean); // Half floats cannot hold the last steps of the accumulation.
		}
		if (history.y > 0.0) {
			blocker = blocker > 0.0 ? mix(history.y, blocker, 1.0 / frames) : history.y;
		}
	}

	imageStore(output_image, pixel, vec4(visibility, blocker, min(-view_pos.z, MAX_HALF_FLOAT), facing_away ? -frames : frames));
#endif

#ifdef MODE_FILTER
	vec4 center = texelFetch(source_shadow, pixel, 0);
	if (center.y == NO_SHADOW) {
		imageStore(output_image, pixel, vec4(0.0));
		return;
	}

	vec3 view_pos = compute_view_pos(pixel, depth);
	float pixel_size = pixel_size_at(view_pos);

	// The penumbra reaches this far to each side of the hard shadow's edge. Filtering over a part of it keeps its shape;
	// pixels with little history need more.
	float penumbra = center.y * params.sun_direction.w;
	float radius = min(penumbra * mix(0.8, 0.4, clamp(abs(center.w) / 16.0, 0.0, 1.0)), pixel_size * 32.0);
	if (radius < pixel_size * 0.75) {
		imageStore(output_image, pixel, vec4(center.x));
		return;
	}

	vec3 shading_normal = fetch_normal(pixel);
	vec3 normal = compute_geometric_normal(pixel, depth, view_pos, shading_normal);
	vec3 tangent = normalize(cross(abs(normal.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0), normal));
	vec3 bitangent = cross(normal, tangent);

	const int SAMPLES = 16;
	const float GOLDEN_ANGLE = 2.39996323;
	float rotation = gradient_noise(vec2(pixel)) * M_TAU;
	float sum = center.x;
	float weight_sum = 1.0;
	for (int i = 0; i < SAMPLES; i++) {
		// A spiral over a disc lying on the surface, so the filter does not smear across depth at grazing angles.
		float r = sqrt((float(i) + 0.5) / float(SAMPLES));
		float angle = float(i) * GOLDEN_ANGLE + rotation;
		vec4 clip = params.projection * vec4(view_pos + (tangent * cos(angle) + bitangent * sin(angle)) * r * radius, 1.0);
		if (clip.w <= 0.0) {
			continue;
		}
		ivec2 tap = ivec2(floor((clip.xy / clip.w * 0.5 + 0.5) * vec2(params.size)));
		if (any(lessThan(tap, ivec2(0))) || any(greaterThanEqual(tap, params.size))) {
			continue;
		}
		vec4 value = texelFetch(source_shadow, tap, 0);
		if (value.y == NO_SHADOW || (value.w < 0.0) != (center.w < 0.0)) {
			continue;
		}
		float weight = surface_weight(view_pos, normal, fetch_view_pos(tap), pixel_size);
		weight *= smoothstep(0.5, 0.9, dot(shading_normal, fetch_normal(tap)));
		weight *= exp(-r * r);
		sum += value.x * weight;
		weight_sum += weight;
	}
	imageStore(output_image, pixel, vec4(sum / weight_sum));
#endif
}
