#[versions]

single = "";
msaa = "#define MSAA";
single_count = "#define COUNT_WORK";
msaa_count = "#define MSAA\n#define COUNT_WORK";

#[compute]
#version 450
#VERSION_DEFINES
// Contact shadows, pass 4, over the listed tiles: from each pixel a short ray towards the light through the depth buffer.
// Out: r = how much of the light is blocked (0 to 1), g = distance from the camera (0: no surface), b = how bright the
// pixel is as a share of a white surface in full light there (the surface's own colour, if the light reaches it).

#include "contact_shadows.glslinc"
#include "contact_shadows_listed.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 1) uniform SCENE_SAMPLER scene_depth;
layout(set = 0, binding = 2) uniform SCENE_SAMPLER scene_normal;
layout(rgba16f, set = 0, binding = 3) uniform restrict writeonly image2D result;
layout(set = 0, binding = 4) uniform sampler2D scene_color;
layout(set = 0, binding = 5, std430) restrict readonly buffer Marks {
	uint marks[]; // from contact_shadows_mark.glsl
};

// Interleaved gradient noise (Jimenez 2014): neighbours differ evenly, so the small blur after this averages it out.
float noise(vec2 pixel) {
	return fract(52.9829189 * fract(dot(pixel, vec2(0.06711056, 0.00583715))));
}

vec3 position_at(ivec2 pixel) {
	return view_position(vec2(pixel), texelFetch(scene_depth, pixel, 0).r);
}

// The surface's own plane from the depth buffer: a normal map must not tilt it. On each axis the neighbour on the same
// surface (the nearer in depth) is used, so the plane does not bend at an edge.
vec3 plane_normal(ivec2 pixel, vec3 here, vec3 shading) {
	ivec2 last = ivec2(frame.size) - 1;
	vec3 right = position_at(min(pixel + ivec2(1, 0), last)) - here;
	vec3 left = here - position_at(max(pixel - ivec2(1, 0), ivec2(0)));
	vec3 down = position_at(min(pixel + ivec2(0, 1), last)) - here;
	vec3 up = here - position_at(max(pixel - ivec2(0, 1), ivec2(0)));
	vec3 across = pixel.x == last.x || (pixel.x > 0 && abs(left.z) < abs(right.z)) ? left : right;
	vec3 along = pixel.y == last.y || (pixel.y > 0 && abs(up.z) < abs(down.z)) ? up : down;
	vec3 normal = cross(across, along);
	float size = length(normal);
	if (size < 1e-12) {
		return shading;
	}
	normal /= size;
	normal *= dot(normal, here) > 0.0 ? -1.0 : 1.0;
	// Nothing like the shading normal: the neighbours are other surfaces (a wire, a leaf's edge).
	return dot(normal, shading) > 0.5 ? normal : shading;
}

void main() {
	ivec2 cell;
	int tile;
	if (!listed_cell(cell, tile)) {
		return;
	}
	ivec2 pixel = cell * frame.stride;
	float depth = texelFetch(scene_depth, pixel, 0).r;
	COUNT(WORK_TRACED, 1);
	COUNT(WORK_TRACE_READS, 1);
	if (depth <= 0.0) {
		imageStore(result, cell, vec4(0.0));
		return;
	}
	vec3 here = view_position(vec2(pixel), depth);
	vec4 nothing = vec4(0.0, -here.z, 0.0, 0.0);
	vec3 shading = normalize(texelFetch(scene_normal, pixel, 0).xyz * 2.0 - 1.0);
	COUNT(WORK_TRACE_READS, 1);
	vec4 to_light = towards_light(here);
	float direct = max(dot(shading, to_light.xyz), 0.0) * falloff(to_light);
	if (direct <= 0.0) {
		imageStore(result, cell, nothing);
		return;
	}
	COUNT(WORK_TRACE_READS, 1);
	float full = luminance(frame.energy.rgb * direct + frame.fill.rgb);
	float share_of_full = luminance(texelFetch(scene_color, pixel, 0).rgb) / max(full, 1e-6);
	nothing.b = clamp(share_of_full, 0.0, 1.0); // not above white: a highlight or a glowing thing says nothing of it
	uint mark = marks[tile];
	if (mark == 0u) {
		imageStore(result, cell, nothing);
		return;
	}
	vec3 normal = plane_normal(pixel, here, shading);
	float bias = least_height(vec2(pixel), depth, here, normal);
	COUNT(WORK_TRACE_READS, 4);

	// One point of the light's disc per pixel: the edge softens with the distance to what blocks it.
	float dither = fract(noise(vec2(pixel)) + frame.phase);
	float turn = 6.2831853 * fract(noise(vec2(pixel) + 47.0) + frame.phase * 1.618);
	float radius = sqrt(fract(noise(vec2(pixel) + 113.0) + frame.phase * 2.414)) * frame.spread;
	if (int(frame.light.w) != LIGHT_DIRECTIONAL) {
		radius /= to_light.w;
	}
	vec3 side = normalize(cross(to_light.xyz, abs(to_light.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0)));
	vec3 other = cross(to_light.xyz, side);
	vec3 direction = normalize(to_light.xyz + (side * cos(turn) + other * sin(turn)) * radius);

	float reach = min(frame.reach, to_light.w * 0.95);
	vec3 start = here + normal * bias * 0.5;
	vec3 from = on_screen(start);
	vec3 to = on_screen(start + direction * reach);
	// The share of the ray to look at, from shares of its length on screen.
	float begin = 0.0;
	float end = 1.0;
	int steps = int(frame.steps);
	if (to.z > 1e-4) {
		vec2 span = to.xy / to.z - from.xy / from.z;
		// Too short on screen to say anything the shadow map does not.
		if (dot(span, span) < 1.0) {
			imageStore(result, cell, nothing);
			return;
		}
		if (frame.cull != 0) {
			vec2 part = vec2(uvec2(mark >> 8, mark >> 16) & 255u) / 255.0;
			part = part * from.z / (to.z - part * (to.z - from.z));
			begin = part.x;
			end = part.y;
		}
	}
	COUNT(WORK_MARCHED, 1);

	float blocked = 0.0;
	float seen = 0.0;
	ivec2 seen_at = pixel;
	uint taken = 0u;
	uint reads = 0u;
	for (int i = 0; i < steps; i++) {
		// Closer together near the surface, where the contact is.
		float share = (float(i) + dither) / float(steps);
		share *= mix(share, 1.0, 0.35);
		if (share < begin) {
			continue;
		}
		if (share > end) {
			break;
		}
		taken++;
		vec3 clip = mix(from, to, share);
		if (clip.z <= 1e-4) {
			break;
		}
		vec2 place = clip.xy / clip.z;
		if (any(lessThan(place, vec2(0.0))) || any(greaterThanEqual(place, frame.size))) {
			break;
		}
		ivec2 there = ivec2(place);
		if (there == pixel) {
			continue;
		}
		if (there != seen_at) {
			seen = texelFetch(scene_depth, there, 0).r;
			seen_at = there;
			reads++;
		}
		if (seen <= 0.0) {
			continue;
		}
		vec3 surface = view_position(vec2(there), seen);
		// The ray is behind what the camera sees there, but not so far that it passes behind it.
		float behind = surface.z - (start.z + direction.z * share * reach);
		if (behind <= 0.0 || behind >= frame.thickness) {
			continue;
		}
		// What blocks the light stands above this surface's own plane; the plane itself never does, at any slope.
		if (dot(surface - here, normal) <= bias) {
			continue;
		}
		float near = 1.0 - share * share;
		float solid = 1.0 - smoothstep(frame.thickness * 0.75, frame.thickness, behind);
		blocked = max(blocked, near * solid);
		if (blocked >= near) {
			break; // no point further on can block more
		}
	}
	COUNT(WORK_STEPS, taken);
	COUNT(WORK_TRACE_READS, reads);
	imageStore(result, cell, vec4(blocked, nothing.gba));
}
