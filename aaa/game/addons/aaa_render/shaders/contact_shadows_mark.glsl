#[versions]

plain = "";
count = "#define COUNT_WORK";

#[compute]
#version 450
#VERSION_DEFINES
// Contact shadows, pass 2: which tiles can hold a contact shadow. A flat tile cannot when nothing its pixels' rays pass
// over stands above its plane, which its neighbours' planes tell. Where something does, the part of the rays that passes
// over it is kept, and only that is marched.

#include "contact_shadows.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in; // one tile each

layout(set = 0, binding = 2, std430) restrict readonly buffer Fits {
	vec4 fits[];
};
// 0: none of its pixels need a ray. Else bit 0 is set, and bits 8 to 15 and 16 to 23 are the part of each ray to look
// at, as shares of its length on screen, times 255.
layout(set = 0, binding = 3, std430) restrict writeonly buffer Marks {
	uint marks[];
};

const uint WHOLE_RAY = 1u | (255u << 16);
const int MOST_COLUMNS = 64; // of tiles along a ray; longer ones are marched untested

float depth_at(vec4 fit, vec2 from_middle) {
	return fit.x + dot(fit.yz, from_middle);
}

uint mark(ivec2 tile) {
	if (frame.cull == 0) {
		return WHOLE_RAY;
	}
	vec4 fit = fits[tile_index(tile)];
	COUNT(WORK_TILE_READS, 1);
	if (fit.x <= 0.0 && fit.w <= 0.0) {
		return 0u; // nothing but sky
	}
	vec2 middle = vec2(tile * TILE) + 3.5;
	if (fit.x - dot(abs(fit.yz), vec2(4.0)) - fit.w <= 0.0) {
		return WHOLE_RAY;
	}
	vec3 here = view_position(middle, fit.x);
	vec3 across = view_position(middle + vec2(4.0, 0.0), depth_at(fit, vec2(4.0, 0.0))) - here;
	vec3 along = view_position(middle + vec2(0.0, 4.0), depth_at(fit, vec2(0.0, 4.0))) - here;
	vec3 normal = normalize(cross(across, along));
	normal *= dot(normal, here) > 0.0 ? -1.0 : 1.0;
	// Half of what the trace asks of a blocker: the rest is for its own plane being a little off this one.
	float height = 0.5 * least_height(middle, fit.x, here, normal);
	if (abs(dot(view_position(middle, fit.x + fit.w) - here, normal)) > height) {
		return WHOLE_RAY; // not flat
	}
	vec4 to_light = towards_light(here);
	float round_middle = 2.0 * max(length(across), length(along));
	if (int(frame.light.w) != LIGHT_DIRECTIONAL && to_light.w - round_middle > 1.0 / frame.energy.w) {
		return 0u; // out of the light's range
	}
	if (dot(normal, to_light.xyz) <= -round_middle / to_light.w) {
		return 0u; // faces away
	}

	// The rays on screen, from the tile's corners.
	vec2 least = vec2(1e6);
	vec2 most = vec2(-1e6);
	float farthest = 0.0;
	for (int i = 0; i < 4; i++) {
		vec2 corner = vec2(i & 1, i >> 1) * 8.0 - 4.0;
		vec3 from = view_position(middle + corner, depth_at(fit, corner));
		vec4 way = towards_light(from);
		vec3 to = from + way.xyz * min(frame.reach, way.w * 0.95);
		vec3 end = on_screen(to);
		if (end.z <= 1e-4) {
			return WHOLE_RAY;
		}
		vec2 span = end.xy / end.z - (middle + corner + frame.sample_at);
		least = min(least, span);
		most = max(most, span);
		farthest = min(farthest, min(from.z, to.z));
	}
	vec2 span = (least + most) * 0.5;
	// The light's disc turns a ray by up to `spread`; one pixel more for rounding.
	float disc = int(frame.light.w) == LIGHT_DIRECTIONAL ? frame.spread : frame.spread / to_light.w;
	float margin = 1.0 + length(span) * disc;
	int major = abs(span.x) >= abs(span.y) ? 0 : 1;
	int minor = 1 - major;
	float way = span[major] < 0.0 ? -1.0 : 1.0;
	// Along the major axis the tile spans 0 to 8, and the rays go up.
	float longest = max(max(least[major] * way, most[major] * way), 0.0) + margin;
	float shortest = max(min(least[major] * way, most[major] * way), 1.0);
	int columns = int(floor((8.0 + longest) / 8.0));
	if (columns > MOST_COLUMNS) {
		return WHOLE_RAY;
	}

	float begin = 1.0;
	float end = 0.0;
	for (int column = 0; column <= columns; column++) {
		// The part of a ray over this column of tiles, whichever of the tile's pixels it starts from.
		float near = clamp((float(column) * 8.0 - 8.0 - margin) / longest, 0.0, 1.0);
		float far = clamp((float(column) * 8.0 + 8.0 + margin) / shortest, 0.0, 1.0);
		if (near >= begin && far <= end) {
			continue;
		}
		vec4 sideways = vec4(near * least[minor], far * least[minor], near * most[minor], far * most[minor]);
		float low = min(min(sideways.x, sideways.y), min(sideways.z, sideways.w)) - margin;
		float high = max(max(sideways.x, sideways.y), max(sideways.z, sideways.w)) + margin + 7.99;
		for (int row = int(floor(low / 8.0)); row <= int(floor(high / 8.0)); row++) {
			ivec2 there = tile;
			there[major] += column * int(way);
			there[minor] += row;
			if (any(lessThan(there, ivec2(0))) || any(greaterThanEqual(there, frame.tiles))) {
				continue;
			}
			vec4 other = fits[tile_index(there)];
			COUNT(WORK_TILE_READS, 1);
			// Its nearest possible surface: its plane, moved forward by its worst pixel.
			vec2 other_middle = vec2(there * TILE) + 3.5;
			float stands = -1e6;
			float nearest = -1e6;
			for (int i = 0; i < 4; i++) {
				vec2 corner = vec2(i & 1, i >> 1) * 7.0 - 3.5;
				float depth = depth_at(other, corner) + other.w;
				if (depth > 0.0) {
					vec3 at = view_position(other_middle + corner, depth);
					stands = max(stands, dot(at - here, normal));
					nearest = max(nearest, at.z);
				}
			}
			// Above this tile's plane, and not behind all of its rays.
			if (stands > height && nearest > farthest) {
				begin = min(begin, near);
				end = max(end, far);
				break;
			}
		}
	}
	if (end <= begin) {
		return 0u;
	}
	return 1u | (uint(floor(begin * 255.0)) << 8) | (uint(ceil(end * 255.0)) << 16);
}

void main() {
	ivec2 tile = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(tile, frame.tiles))) {
		return;
	}
	marks[tile_index(tile)] = mark(tile);
}
