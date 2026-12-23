#[compute]

#version 460

#VERSION_DEFINES

#ifdef TRACE_SCENE
#extension GL_EXT_ray_query : require
#extension GL_EXT_nonuniform_qualifier : require
#endif

// Final gather: the indirect diffuse light of every visible surface from its own rays, instead of from the probe grid
// around it. The rays read the probes where they land, so the probes' coarse grid only shows after a bounce. Corners,
// gaps under props and small objects get the light that really reaches them.
//
// MODE_TRACE     One cosine distributed ray per 2x2 pixels. Writes the light it finds and how far it went. TRACE_SCENE traces
//                the ray tracing scene. TRACE_SCREEN is for GPUs that cannot: it follows the ray through the depth buffer,
//                takes the light of what it hits from the previous frame, and reads the probes where it loses the ray.
// MODE_TEMPORAL  Reprojects the previous frames' result, along with what moved, and accumulates.
// MODE_BLUR      Blurs along the surface, less where the rays hit something near. Runs twice; the first result is what the
//                next frame accumulates onto.
// MODE_RESOLVE   Brings the result to full resolution and writes it over the probes' light in the GI ambient buffer.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#ifdef MODE_TRACE
#define PROBE_VOLUMES_SET 0
#include "probe_gi_volumes_inc.glsl"

#ifdef TRACE_SCENE
// Glass and instances with GI mode Disabled, as the probes see the scene.
#define RT_IGNORE_INSTANCE_FLAGS RT_INSTANCE_FLAG_NO_PROBE_RAYS
#define RT_SCENE_SET 0
#include "ray_tracing_scene_inc.glsl"
#endif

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

	ivec2 size; // Of the depth and normal buffers.
	ivec2 gather_size; // Half of that, rounded up. Gather pixel p stands for pixel p * 2.

	uint frame;
	bool orthogonal;
	float pixel_size; // World size of a pixel: at distance 1.0, or everywhere if orthogonal.
	float lod_threshold; // In pixels.

	bool history_valid;
	int output_shift; // 1 if the GI buffers are half the size of the depth buffer.
	bool screen_space; // TRACE_SCREEN instead of TRACE_SCENE.
	bool last_frame_valid; // Whether source_last_frame holds the previous frame.

	bool motion_valid; // Whether source_motion holds what moved.
}
params;

// Light: rgb, and in alpha the frames accumulated (0.0 for pixels that gather no light).
// Guide: linear depth, and the inverse of the rays' hit distance.
// Stats: of the rays' luminance, never blurred: the mean, the root mean square, and the mean of the last few frames.

#ifdef MODE_TRACE
layout(rgba16f, set = PASS_SET, binding = 3) uniform restrict writeonly image2D output_light; // a: inverse hit distance, or -1.0.
#ifdef TRACE_SCREEN
layout(set = PASS_SET, binding = 4) uniform sampler2D source_last_frame; // Linear filtering. The lit scene.
layout(set = PASS_SET, binding = 5) uniform sampler2D source_history_guide;
layout(set = PASS_SET, binding = 6) uniform sampler2D source_history;
#endif
#endif

#ifdef MODE_TEMPORAL
layout(set = PASS_SET, binding = 3) uniform sampler2D source_trace;
layout(set = PASS_SET, binding = 4) uniform sampler2D source_history;
layout(set = PASS_SET, binding = 5) uniform sampler2D source_history_guide;
layout(set = PASS_SET, binding = 6) uniform sampler2D source_history_stats;
layout(rgba16f, set = PASS_SET, binding = 7) uniform restrict writeonly image2D output_light;
layout(rg16f, set = PASS_SET, binding = 8) uniform restrict writeonly image2D output_guide;
layout(rgba16f, set = PASS_SET, binding = 9) uniform restrict writeonly image2D output_stats;
layout(set = PASS_SET, binding = 10) uniform sampler2D source_motion; // See ray_tracing_gather_motion.glsl.
#endif

#ifdef MODE_BLUR
layout(set = PASS_SET, binding = 3) uniform sampler2D source_light;
layout(set = PASS_SET, binding = 4) uniform sampler2D source_guide;
layout(rgba16f, set = PASS_SET, binding = 5) uniform restrict writeonly image2D output_light;

layout(push_constant, std430) uniform PushConstant {
	float min_radius; // In gather pixels.
	float frames_falloff; // How fast the blur shrinks with the frames accumulated.
	float rotation;
	float pad;
}
push_constant;
#endif

#ifdef MODE_RESOLVE
layout(set = PASS_SET, binding = 3) uniform sampler2D source_light;
layout(rgba16f, set = PASS_SET, binding = 4) uniform restrict image2D ambient_buffer;
#endif

#include "ray_tracing_screen_inc.glsl"

#define MAX_PATH_RAYS 3u // Rays that end near where they start go on from there.
#define MAX_FRAMES 48.0
#define FAST_FRAMES 4.0 // What the mean of the last few frames covers.
#define AREA_RADIUS 3 // Of the surface around a pixel that its rays are compared with, in gather pixels.
// The most a ray may bring, compared to the mean of those around it. Next to a lamp there is no upper limit to the light a ray
// can find, and one such ray would show as a bright spot for as long as the history lasts.
#define FIREFLY_LIMIT 16.0
// Keeps the inverse of the hit distance finite, and so the blur from vanishing next to a wall.
#define MIN_HIT_DISTANCE 0.02

float luminance(vec3 p_color) {
	return dot(p_color, vec3(0.2126, 0.7152, 0.0722));
}

ivec2 gather_to_pixel(ivec2 p_gather_pixel) {
	return min(p_gather_pixel * 2, params.size - 1);
}

float normal_weight(vec3 p_a, vec3 p_b) {
	return smoothstep(0.6, 0.95, dot(p_a, p_b));
}

#ifdef MODE_TRACE
// The volume whose lights and sky a surface sees, or PROBE_GI_MAX_VOLUMES outside of them all. Where a volume fades out, the
// noise picks it as often as it has weight.
uint pick_volume(vec3 p_position, float p_noise) {
	uint volume = PROBE_GI_MAX_VOLUMES;
	for (uint i = 0u; i < rt_probe_volumes.count; i++) {
		if (probe_volume_fade(rt_probe_volumes.data[i], p_position) > p_noise) {
			volume = i;
			break;
		}
	}
	return volume;
}
#endif

#ifdef TRACE_SCENE
// Light that comes straight from light sources. In a volume those are its own lights, as for the probes, sun included.
vec3 surface_direct(RTSurface s, uint p_volume) {
	if (p_volume == PROBE_GI_MAX_VOLUMES) {
		return rt_surface_sun(s) * rt_frame.to_sky[2].w;
	}
	vec3 light = vec3(0.0);
	uint light_count = rt_probe_volumes.data[p_volume].light_count;
	for (uint i = 0u; i < light_count; i++) {
		ProbeLight l = rt_probe_lights.data[p_volume * PROBE_GI_MAX_LIGHTS + i];
		vec3 to_light;
		float dist;
		vec3 irradiance = probe_light_irradiance(l, s.position, s.normal, to_light, dist);
		if (irradiance == vec3(0.0)) {
			continue;
		}
		if (l.spot.z > 0.5 && dist > 0.02 && !rt_visible(s.position + s.geometric_normal * 0.01, to_light, dist - 0.02)) {
			continue;
		}
		light += irradiance;
	}
	return light;
}

#endif

#ifdef MODE_TRACE
// The distance between probes. The indirect light at a hit nearer than this to where the ray started is not in the probes: they
// do not see the gap in between, and would light it as if it were open.
float near_distance(uint p_volume) {
	if (p_volume == PROBE_GI_MAX_VOLUMES) {
		return 1.0;
	}
	VolumeData v = rt_probe_volumes.data[p_volume];
	vec3 spacing = v.probe_spacing * vec3(length(v.to_world[0].xyz), length(v.to_world[1].xyz), length(v.to_world[2].xyz));
	return min(spacing.x, min(spacing.y, spacing.z));
}
vec3 cosine_direction(vec3 p_normal, vec3 p_geometric_normal, vec2 p_xi) {
	vec3 tangent = normalize(cross(abs(p_normal.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0), p_normal));
	vec3 bitangent = cross(p_normal, tangent);
	float angle = p_xi.y * M_TAU;
	vec3 dir = (tangent * cos(angle) + bitangent * sin(angle)) * sqrt(p_xi.x) + p_normal * sqrt(1.0 - p_xi.x);
	float below = dot(dir, p_geometric_normal);
	if (below < 0.0) {
		dir -= 2.0 * below * p_geometric_normal; // A normal map can bend rays into the surface itself.
	}
	return normalize(dir);
}

// PCG 3D (Jarzynski and Olano 2020).
vec3 hash_noise(uvec3 p_seed) {
	uvec3 v = p_seed * 1664525u + 1013904223u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	v ^= v >> 16u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	return vec3(v >> 8u) / 16777216.0;
}
#endif

#ifdef TRACE_SCREEN
#define MARCH_STEPS 24
#define REFINE_STEPS 4
#define HIDDEN_STEPS 8 // To see how large the thing is that hides a ray.
#define MAX_MARCH_SPACINGS 8.0 // How far to follow rays, in distances between probes.
#define HIDDEN_ALBEDO 0.5 // Of surfaces that are not on screen.

vec3 ndc_to_view(vec3 p_ndc) {
	vec4 pos = params.inv_projection * vec4(p_ndc, 1.0);
	return pos.xyz / pos.w;
}

ivec2 ndc_to_pixel(vec2 p_ndc) {
	return clamp(ivec2((p_ndc * 0.5 + 0.5) * vec2(params.size)), ivec2(0), params.size - 1);
}

struct ScreenHit {
	bool found;
	float distance; // To the hit, or as far as the ray could be followed.
	ivec2 pixel;
	float depth_behind; // How far behind the surface at the pixel the ray passed, or -1.0 if it did not.
	float hidden_length; // How far the ray stays behind something from there on.
};

// Follows a view space ray through the depth buffer. It finds nothing if it leaves the screen or passes behind something:
// nothing tells how thick that is, or what is behind it.
ScreenHit march(vec3 p_view_pos, vec3 p_normal, vec3 p_origin, vec3 p_dir, float p_max_distance, float p_jitter) {
	// Stay in front of the camera.
	float max_distance = p_dir.z > 0.0 ? min(p_max_distance, -p_origin.z * 0.95 / p_dir.z) : p_max_distance;
	vec4 clip_start = params.projection * vec4(p_origin, 1.0);
	vec4 clip_end = params.projection * vec4(p_origin + p_dir * max_distance, 1.0);
	vec3 start = clip_start.xyz / clip_start.w;
	vec3 delta = clip_end.xyz / clip_end.w - start;

	// Up to the edge of the screen. Along the projected ray depth is linear, unlike distance.
	vec2 to_edge = (mix(vec2(-1.0), vec2(1.0), greaterThan(delta.xy, vec2(0.0))) - start.xy) / mix(delta.xy, vec2(1e-6), lessThan(abs(delta.xy), vec2(1e-6)));
	float s_end = clamp(min(abs(to_edge.x), abs(to_edge.y)), 0.0, 1.0);
	float pixels = max(length(delta.xy * 0.5 * vec2(params.size)) * s_end, 1e-3);

	// Every pixel near the start, where contacts are, and longer steps further on.
	float s = 0.0;
	float s_prev = 0.0;
	bool behind = false;
	ScreenHit result = ScreenHit(false, 0.0, ivec2(0), -1.0, 0.0);
	for (int i = 0; i < MARCH_STEPS; i++) {
		float x = float(i) + 0.5 + p_jitter;
		float walked = x + max(pixels - float(MARCH_STEPS), 0.0) * (x * x) / float(MARCH_STEPS * MARCH_STEPS);
		if (walked > pixels) {
			break;
		}
		s_prev = s;
		s = s_end * walked / pixels;
		vec3 ndc = start + delta * s;
		result.pixel = ndc_to_pixel(ndc.xy);
		float scene_depth = texelFetch(source_depth, result.pixel, 0).x;
		if (scene_depth > ndc.z) {
			// Pixels of the surface the ray starts from may seem to cover it at grazing angles.
			vec3 ofs = compute_view_pos(result.pixel, scene_depth) - p_view_pos;
			if (dot(ofs, p_normal) > 0.02 * length(ofs) + pixel_size_at(p_view_pos)) {
				behind = true;
				break;
			}
		}
	}

	if (behind) {
		for (int i = 0; i < REFINE_STEPS; i++) {
			float s_mid = (s_prev + s) * 0.5;
			vec3 ndc = start + delta * s_mid;
			ivec2 mid_pixel = ndc_to_pixel(ndc.xy);
			if (texelFetch(source_depth, mid_pixel, 0).x > ndc.z) {
				s = s_mid;
				result.pixel = mid_pixel;
			} else {
				s_prev = s_mid;
			}
		}
		// If the ray went through the surface there, it is close to it now.
		vec3 scene_pos = fetch_view_pos(result.pixel);
		vec3 ray_pos = ndc_to_view(start + delta * s);
		float last_step = length(ray_pos - ndc_to_view(start + delta * s_prev));
		result.found = abs(dot(ray_pos - scene_pos, fetch_normal(result.pixel))) < last_step + 2.0 * pixel_size_at(scene_pos);
		if (!result.found) {
			s = s_prev;
			vec3 lost_pos = ndc_to_view(start + delta * s);
			result.depth_behind = max(scene_pos.z - lost_pos.z, 0.0);
			float s_hidden = s;
			for (int i = 1; i <= HIDDEN_STEPS; i++) {
				float x = float(i) / float(HIDDEN_STEPS);
				float s_next = mix(s, s_end, x * x);
				vec3 ndc = start + delta * s_next;
				if (texelFetch(source_depth, ndc_to_pixel(ndc.xy), 0).x <= ndc.z) {
					break;
				}
				s_hidden = s_next;
			}
			result.hidden_length = distance(ndc_to_view(start + delta * s_hidden), lost_pos);
		}
	} else {
		s = s_end;
	}
	// Undo the perspective.
	result.distance = max_distance * s * clip_start.w / mix(clip_end.w, clip_start.w, s);
	return result;
}

// The light a visible surface gave off in the previous frame. False if it was not visible then.
bool fetch_last_frame(vec3 p_view_pos, vec3 p_world_pos, out vec3 r_light) {
	r_light = vec3(0.0);
	if (!params.last_frame_valid) {
		return false;
	}
	vec4 prev_view_pos = params.view_to_prev_view * vec4(p_view_pos, 1.0);
	vec4 prev_clip = params.prev_projection * prev_view_pos;
	if (prev_clip.w <= 0.0) {
		return false;
	}
	vec2 uv = prev_clip.xy / prev_clip.w * 0.5 + 0.5;
	if (any(lessThan(uv, vec2(0.0))) || any(greaterThanEqual(uv, vec2(1.0)))) {
		return false;
	}
	ivec2 prev_gather_pixel = min(ivec2(uv * vec2(params.size) * 0.5), params.gather_size - 1);
	float prev_depth = texelFetch(source_history_guide, prev_gather_pixel, 0).x;
	if (abs(prev_depth + prev_view_pos.z) > -prev_view_pos.z * 0.05 + 4.0 * pixel_size_at(p_view_pos)) {
		return false;
	}
	r_light = textureLod(source_last_frame, uv, 0.0).rgb;
	if (!(dot(r_light, vec3(1.0)) < MAX_HALF_FLOAT)) {
		return false; // What is not a number would never leave the feedback again.
	}

	// The previous frame holds this very light, reflected. That gives the further bounces, and dies down because surfaces
	// reflect less than they receive. An energy above 1.0 would break that, so take it out. The albedo is not known, but the
	// surface cannot have reflected more than it received.
	float energy = volume_energy(p_world_pos);
	if (energy > 1.0) {
		vec3 gathered = min(r_light, texelFetch(source_history, prev_gather_pixel, 0).rgb);
		r_light -= gathered * (1.0 - 1.0 / energy);
	}
	return true;
}

// The light along a ray that was lost on its way, from the probes. The volume is the one the ray started in.
vec3 lost_ray_light(vec3 p_view_pos, vec3 p_world_pos, vec3 p_normal, vec3 p_reached, vec3 p_dir, ScreenHit p_ray, uint p_volume, float p_spacing, float p_energy) {
	vec4 probes = probe_volumes_radiance(p_reached, p_normal, p_dir);
	// Rays lost at once, as those along the edges of the screen are, leave the light as it is without a gather.
	float followed = clamp(p_ray.distance / (0.25 * p_spacing), 0.0, 1.0);
	if (followed < 1.0) {
		vec3 to_camera = normalize(params.orthogonal ? params.cam_to_world[2].xyz : params.cam_to_world[3].xyz - p_world_pos);
		probes = mix(probe_volumes_light(p_world_pos, p_normal, to_camera, false), probes, followed);
	}
	vec3 sky = probe_sky_light(rt_probe_volumes.data[p_volume], rt_probe_sky, rt_linear_mipmap_clamp, p_dir);
	vec3 light = probes.rgb + sky * p_energy * (1.0 - probes.a);

	// A ray that passed close behind something most likely hit it, on the side that cannot be seen. That side gets the light
	// that comes against the ray. Without this, everything would seem to float. Things are about as thick as they are large.
	float thickness = max(p_spacing, p_ray.hidden_length);
	if (p_ray.depth_behind >= 0.0 && p_ray.depth_behind < thickness) {
		float relative = p_ray.depth_behind / thickness;
		vec3 hidden = probe_volumes_light(p_reached, -p_dir, vec3(0.0), false).rgb;
		// Close to where the ray started, that is the light of the surface it left, which the probes do not see get darker
		// towards the contact.
		vec3 here;
		if (followed < 1.0 && fetch_last_frame(p_view_pos, p_world_pos, here)) {
			hidden = mix(here, hidden, followed);
		}
		hidden *= HIDDEN_ALBEDO * p_energy;
		light = mix(hidden, light, relative * relative);
	}
	return light;
}
#endif

#ifdef MODE_TEMPORAL
struct History {
	vec4 light;
	float inv_hit;
	vec3 stats; // The mean square in y, unlike in the texture.
};

vec3 fetch_stats(ivec2 p_gather_pixel) {
	vec3 stats = texelFetch(source_history_stats, p_gather_pixel, 0).xyz;
	stats.y *= stats.y;
	return stats;
}

bool fetch_history(ivec2 p_gather_pixel, float p_expected_depth, float p_tolerance, out History r_history) {
	if (any(lessThan(p_gather_pixel, ivec2(0))) || any(greaterThanEqual(p_gather_pixel, params.gather_size))) {
		return false;
	}
	vec2 guide = texelFetch(source_history_guide, p_gather_pixel, 0).xy;
	r_history = History(texelFetch(source_history, p_gather_pixel, 0), guide.y, fetch_stats(p_gather_pixel));
	return r_history.light.a > 0.0 && luminance(r_history.light.rgb) >= 0.0 && abs(guide.x - p_expected_depth) <= p_tolerance;
}
#endif

void main() {
	ivec2 pos = ivec2(gl_GlobalInvocationID.xy);

#ifdef MODE_RESOLVE
	ivec2 pixel = pos << params.output_shift;
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
#else
	if (any(greaterThanEqual(pos, params.gather_size))) {
		return;
	}
	ivec2 pixel = gather_to_pixel(pos);
#endif

	float depth = texelFetch(source_depth, pixel, 0).x;
	bool gathers = depth != 0.0;
#ifdef MODE_TEMPORAL
	vec4 current = texelFetch(source_trace, pos, 0);
	gathers = gathers && current.a >= 0.0;
#endif
	if (!gathers) {
#ifdef MODE_TRACE
		imageStore(output_light, pos, vec4(0.0, 0.0, 0.0, -1.0));
#endif
#ifdef MODE_TEMPORAL
		imageStore(output_light, pos, vec4(0.0));
		// Rays can still hit a surface that gathers no light, and check its depth.
		imageStore(output_guide, pos, vec4(depth == 0.0 ? 0.0 : min(-compute_view_pos(pixel, depth).z, MAX_HALF_FLOAT), 0.0, 0.0, 0.0));
		imageStore(output_stats, pos, vec4(0.0));
#endif
#ifdef MODE_BLUR
		imageStore(output_light, pos, vec4(0.0));
#endif
		return;
	}

	vec3 view_pos = compute_view_pos(pixel, depth);
	vec3 shading_normal = fetch_normal(pixel);
	vec3 normal = compute_geometric_normal(pixel, depth, view_pos, shading_normal);

#ifdef MODE_TRACE
	mat3 to_world = mat3(params.cam_to_world);
	vec3 world_pos = (params.cam_to_world * vec4(view_pos, 1.0)).xyz;
	vec3 world_normal = normalize(to_world * shading_normal);
	vec3 world_geometric = normalize(to_world * normal);
	vec3 origin = world_pos + world_geometric * ray_origin_bias(view_pos, world_pos);

	// Every pixel walks the R2 sequence from its own start, so its rays spread evenly over the frames that are accumulated.
	vec2 xi = vec2(gradient_noise(vec2(pos)), gradient_noise(vec2(pos.yx) + 47.0));
	xi = fract(xi + float(params.frame) * vec2(0.7548776662, 0.5698402910));
	vec3 dir = cosine_direction(world_normal, world_geometric, xi);

	// First of all: Mesa's software driver crashes if the volumes are first read by the lookup or the loop below.
	vec3 throughput = vec3(volume_energy(world_pos));
	const uint seed = params.frame * (MAX_PATH_RAYS + 1u);
#ifdef TRACE_SCENE
	const uint start_volume = pick_volume(world_pos, hash_noise(uvec3(pos, seed)).z);
#else
	const uint start_volume = pick_volume(world_pos, 0.0); // Always the same: pixels without one gather nothing.
#endif
	vec3 light = vec3(0.0);
	float inv_hit = 0.0;
#ifdef TRACE_SCENE
	for (uint i = 0u; i < MAX_PATH_RAYS; i++) {
		RTHit hit;
		if (!rt_trace(origin, dir, 1e5, RT_MASK_VISIBLE, hit)) {
			light += throughput * (start_volume == PROBE_GI_MAX_VOLUMES ? rt_environment_light(dir, min(2.0, RT_MAX_ROUGHNESS_LOD)) : probe_sky_light(rt_probe_volumes.data[start_volume], rt_probe_sky, rt_linear_mipmap_clamp, dir));
			break;
		}
		if (i == 0u) {
			inv_hit = 1.0 / max(hit.t, MIN_HIT_DISTANCE);
		}
		if (rt_hit_backface(hit, dir)) {
			break; // Behind a one-sided wall there is no light to find.
		}
		RTSurface s = rt_surface_from_hit(hit, origin, dir);
		RTInstance inst = rt_instances.data[hit.instance];
		bool lightmapped;
		if ((inst.lightmap & 0xFFu) < uint(RT_MAX_LIGHTMAPS)) {
			vec3 irradiance = rt_surface_indirect(s, inst, true, lightmapped);
			if (rt_frame.sun_color.w < 0.5) { // The lightmap does not hold the sun.
				irradiance += rt_surface_sun(s) * rt_frame.to_sky[2].w;
			}
			light += throughput * (s.albedo * irradiance + s.emission);
			break;
		}
		s.albedo = min(s.albedo, vec3(0.9)); // As for the probes: light must not build up over the bounces.
		vec3 noise = hash_noise(uvec3(pos, seed + i + 1u));
		uint volume = pick_volume(s.position, noise.z);
		light += throughput * (s.albedo * surface_direct(s, volume) + s.emission);
		throughput *= s.albedo;
		if (i == MAX_PATH_RAYS - 1u || hit.t > near_distance(volume)) {
			light += throughput * rt_surface_indirect(s, inst, true, lightmapped);
			break;
		}
		if (volume != PROBE_GI_MAX_VOLUMES) {
			throughput *= rt_probe_volumes.data[volume].bounce;
		}
		origin = s.position + s.geometric_normal * 0.002;
		dir = cosine_direction(s.normal, s.geometric_normal, noise.xy);
	}
#else
	if (start_volume == PROBE_GI_MAX_VOLUMES) {
		imageStore(output_light, pos, vec4(0.0, 0.0, 0.0, -1.0)); // There are no probes to fall back to.
		return;
	}
	float spacing = near_distance(start_volume);
	vec3 view_origin = view_pos + normal * ray_origin_bias(view_pos, world_pos);
	ScreenHit hit = march(view_pos, normal, view_origin, transpose(to_world) * dir, spacing * MAX_MARCH_SPACINGS, hash_noise(uvec3(pos, seed + 1u)).z);
	vec3 reached = origin + dir * hit.distance;
	if (hit.found && fetch_last_frame(fetch_view_pos(hit.pixel), reached, light)) {
		light *= throughput;
	} else {
		light = lost_ray_light(view_pos, world_pos, world_normal, reached, dir, hit, start_volume, spacing, throughput.x);
	}
	inv_hit = 1.0 / max(hit.distance, MIN_HIT_DISTANCE);
#endif
	// One value that is not a number would spread through the history to the whole surface.
	if (!(luminance(light) >= 0.0)) {
		light = vec3(0.0);
	}
	light = min(light, vec3(MAX_HALF_FLOAT));
	imageStore(output_light, pos, vec4(light, inv_hit));
#endif

#ifdef MODE_TEMPORAL
	float pixel_size = pixel_size_at(view_pos);

	// Reproject by position, without the jitter of temporal anti-aliasing, which would blur the history every frame. Surfaces
	// that moved take their history along: at the place where they are now, there is only that of what was there before.
	History history = History(vec4(0.0), 0.0, vec3(0.0));
	float history_weight = 0.0;
	ivec2 history_ofs = ivec2(0);
	if (params.history_valid) {
		vec4 prev_view_pos = params.view_to_prev_view * vec4(view_pos, 1.0);
		if (params.motion_valid) {
			vec4 motion = texelFetch(source_motion, pos, 0);
			if (abs(motion.a + view_pos.z) < -view_pos.z * 0.001) { // A half float is exact to 0.0005 of its value.
				prev_view_pos.xyz = view_pos + motion.xyz;
			}
		}
		vec4 prev_clip = params.prev_projection * prev_view_pos;
		if (prev_clip.w > 0.0) {
			vec2 prev_pos = ((prev_clip.xy / prev_clip.w * 0.5 + 0.5) * vec2(params.size) - 0.5) * 0.5;
			history_ofs = ivec2(round(prev_pos)) - pos;
			vec3 view_dir = params.orthogonal ? vec3(0.0, 0.0, 1.0) : normalize(-view_pos);
			float tolerance = -view_pos.z * 0.005 + 4.0 * pixel_size / max(abs(dot(normal, view_dir)), 0.05);
			ivec2 base = ivec2(floor(prev_pos));
			vec2 f = prev_pos - vec2(base);
			for (int i = 0; i < 4; i++) {
				ivec2 ofs = ivec2(i & 1, i >> 1);
				History value;
				if (fetch_history(base + ofs, -prev_view_pos.z, tolerance, value)) {
					vec2 w = mix(1.0 - f, f, vec2(ofs));
					history.light += value.light * w.x * w.y;
					history.inv_hit += value.inv_hit * w.x * w.y;
					history.stats += value.stats * w.x * w.y;
					history_weight += w.x * w.y;
				}
			}
		}
	}

	bool has_history = history_weight > 0.01;
	if (has_history) {
		history.light /= history_weight;
		history.inv_hit /= history_weight;
		history.stats /= history_weight;
	}

	// The surface around the pixel: the mean of its other rays this frame, and its history.
	vec3 area = has_history ? history.stats : vec3(0.0);
	float weight_sum = has_history ? 1.0 : 0.0;
	float rays_around = 0.0;
	float rays_weight = 0.0;
	for (int y = -AREA_RADIUS; y <= AREA_RADIUS; y++) {
		for (int x = -AREA_RADIUS; x <= AREA_RADIUS; x++) {
			ivec2 neighbor = pos + ivec2(x, y);
			if (neighbor == pos || any(lessThan(neighbor, ivec2(0))) || any(greaterThanEqual(neighbor, params.gather_size))) {
				continue;
			}
			vec4 ray = texelFetch(source_trace, neighbor, 0);
			if (ray.a < 0.0) {
				continue;
			}
			float weight = surface_weight(view_pos, normal, fetch_view_pos(gather_to_pixel(neighbor)), pixel_size * 2.0);
			rays_around += luminance(ray.rgb) * weight;
			rays_weight += weight;

			ivec2 prev_neighbor = neighbor + history_ofs;
			if (!has_history || any(lessThan(prev_neighbor, ivec2(0))) || any(greaterThanEqual(prev_neighbor, params.gather_size)) || texelFetch(source_history, prev_neighbor, 0).a <= 0.0) {
				continue;
			}
			area += fetch_stats(prev_neighbor) * weight;
			weight_sum += weight;
		}
	}
	area /= max(weight_sum, 1e-5);

	vec3 light = current.rgb;
	float inv_hit = current.a;
	if (rays_weight + weight_sum > 1.0) { // Otherwise there is nothing to compare with.
		float usual = max(rays_around / max(rays_weight, 1e-5), area.x);
		light *= min(FIREFLY_LIMIT * usual / max(luminance(light), 1e-5), 1.0);
	}
	float lum = luminance(light);
	vec3 stats = vec3(lum, lum * lum, lum);
	float frames = 1.0;
	if (has_history) {
		frames = history.light.a;

		// When the light changes, the mean of the last few frames leaves the long one by more than the rays' own spread
		// explains. Averaged over the surface around the pixel this shows within a few frames, even where few rays bring most
		// of the light. The blurred light would not do for this: it differs from the rays wherever light changes in space.
		float variance = max(area.y - area.x * area.x, 0.0) / (weight_sum * FAST_FRAMES);
		// The probes that the rays read never stand quite still.
		float deviation = sqrt(variance + 0.0009 * area.x * area.x) + 1e-5;
		float changed = smoothstep(2.0, 4.0, abs(area.z - area.x) / deviation);

		// Bring the history to the new brightness rather than drop it, and let its color follow soon.
		float ratio = mix(1.0, clamp(area.z / max(area.x, 1e-5), 0.0, 8.0), changed);
		history.light.rgb *= ratio;
		history.stats.xy *= vec2(ratio, ratio * ratio);
		frames = min(frames, mix(MAX_FRAMES, FAST_FRAMES, changed));

		frames = min(frames + 1.0, MAX_FRAMES);
		light = mix(history.light.rgb, light, 1.0 / frames);
		inv_hit = mix(history.inv_hit, inv_hit, 1.0 / frames);
		stats = mix(history.stats, stats, vec3(1.0 / frames, 1.0 / frames, 1.0 / min(frames, FAST_FRAMES)));
	}
	stats.y = sqrt(stats.y);
	imageStore(output_light, pos, vec4(light, frames));
	imageStore(output_guide, pos, vec4(min(-view_pos.z, MAX_HALF_FLOAT), inv_hit, 0.0, 0.0));
	imageStore(output_stats, pos, vec4(min(stats, vec3(MAX_HALF_FLOAT)), 0.0));
#endif

#ifdef MODE_BLUR
	vec4 center = texelFetch(source_light, pos, 0);
	float pixel_size = pixel_size_at(view_pos) * 2.0;

	// Light changes along a surface as fast as what it comes from is near. More frames need less blur.
	float hit_distance = 1.0 / max(texelFetch(source_guide, pos, 0).y, 1e-3);
	float frames_scale = 1.0 / (1.0 + push_constant.frames_falloff * (center.a - 1.0));
	float radius = clamp(hit_distance * 0.35 * frames_scale, pixel_size * push_constant.min_radius, pixel_size * 24.0);

	vec3 tangent = normalize(cross(abs(normal.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0), normal));
	vec3 bitangent = cross(normal, tangent);

	const int SAMPLES = 12;
	const float GOLDEN_ANGLE = 2.39996323;
	float rotation = (gradient_noise(vec2(pos)) + push_constant.rotation) * M_TAU;
	vec3 sum = center.rgb;
	float weight_sum = 1.0;
	for (int i = 0; i < SAMPLES; i++) {
		// A spiral over a disc lying on the surface, so the filter does not smear across depth at grazing angles.
		float r = sqrt((float(i) + 0.5) / float(SAMPLES));
		float angle = float(i) * GOLDEN_ANGLE + rotation;
		vec4 clip = params.projection * vec4(view_pos + (tangent * cos(angle) + bitangent * sin(angle)) * r * radius, 1.0);
		if (clip.w <= 0.0) {
			continue;
		}
		// The nearest gather pixel; p stands for the center of pixel p * 2. An uneven rounding would make the history drift.
		ivec2 tap = ivec2(round(((clip.xy / clip.w * 0.5 + 0.5) * vec2(params.size) - 0.5) * 0.5));
		if (any(lessThan(tap, ivec2(0))) || any(greaterThanEqual(tap, params.gather_size))) {
			continue;
		}
		vec4 value = texelFetch(source_light, tap, 0);
		if (value.a <= 0.0) {
			continue;
		}
		ivec2 tap_pixel = gather_to_pixel(tap);
		float weight = surface_weight(view_pos, normal, fetch_view_pos(tap_pixel), pixel_size);
		weight *= normal_weight(shading_normal, fetch_normal(tap_pixel));
		weight *= exp(-r * r);
		sum += value.rgb * weight;
		weight_sum += weight;
	}
	imageStore(output_light, pos, vec4(sum / weight_sum, center.a));
#endif

#ifdef MODE_RESOLVE
	float pixel_size = pixel_size_at(view_pos) * 2.0;
	ivec2 base = pixel >> 1;
	vec2 f = vec2(pixel & 1) * 0.5;
	vec3 sum = vec3(0.0);
	float weight_sum = 0.0;
	// The nearest four first; the ring around them if none is on this surface.
	for (int ring = 0; ring < 2 && weight_sum < 0.01; ring++) {
		for (int y = -ring; y <= 1 + ring; y++) {
			for (int x = -ring; x <= 1 + ring; x++) {
				ivec2 tap = base + ivec2(x, y);
				if (any(lessThan(tap, ivec2(0))) || any(greaterThanEqual(tap, params.gather_size))) {
					continue;
				}
				vec4 value = texelFetch(source_light, tap, 0);
				if (value.a <= 0.0) {
					continue;
				}
				vec2 w = ring == 0 ? 1.0 - abs(vec2(x, y) - f) : vec2(1.0);
				ivec2 tap_pixel = gather_to_pixel(tap);
				float weight = w.x * w.y * surface_weight(view_pos, normal, fetch_view_pos(tap_pixel), pixel_size) * normal_weight(shading_normal, fetch_normal(tap_pixel));
				sum += value.rgb * weight;
				weight_sum += weight;
			}
		}
	}
	// Something thinner than the gather's pixels keeps the light of the probes.
	if (weight_sum >= 0.01) {
		// Rays through the scene bring the environment's light too. Without them the scene shader still blends it in where the
		// volumes fade out.
		float coverage = params.screen_space ? imageLoad(ambient_buffer, pos).a : 1.0;
		imageStore(ambient_buffer, pos, vec4(sum / weight_sum, coverage));
	}
#endif
}
