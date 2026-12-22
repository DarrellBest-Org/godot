// The surface of a level body of water (AaaWaterSurface). One opaque-looking layer in the transparent pass:
//   out = (1 - F) * what lies below, bent and absorbed + light scattered in the water + F * the mirrored scene
// Refraction and reflection follow the same rippled normal; ripples too small for the pixel become roughness.
shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back;

#include "water_common.gdshaderinc"

group_uniforms body;
uniform vec3 absorption = vec3(0.34, 0.057, 0.012);  // per metre, linear red, green, blue
uniform vec3 scattering = vec3(0.01);                // per metre, isotropic equivalent (b(1 - g))
// Light coming down through the water to what is seen below is absorbed too. 0 for scenes that do that themselves.
uniform float downwelling : hint_range(0.0, 1.0) = 1.0;
// A diffuse bottom seen through the surface looks darker than in air: radiance spreads by 1/n^2 on the way out, and
// part of what cannot leave comes back (0.5625 / (1 - 0.48 * albedo); 0.72 for a mid-grey bottom).
uniform float submerged_gain : hint_range(0.0, 1.0) = 0.72;

group_uniforms surface;
uniform vec2 half_size = vec2(1.0);
uniform mat4 water_from_world;
uniform float micro_roughness = 0.00002;             // slope variance below the shortest wave
uniform float bend : hint_range(0.0, 1.0) = 1.0;     // refraction strength, 1 physical
uniform float meniscus : hint_range(0.0, 1.0) = 1.0;

group_uniforms film;
uniform float film : hint_range(0.0, 1.0) = 0.0;
uniform vec3 film_color : source_color = vec3(0.42, 0.38, 0.3);
uniform vec2 film_drift = vec2(0.0);

group_uniforms reflection;
uniform float reflection_distance = 4.0;             // metres to a typical reflected thing: how far ripples smear it
uniform bool screen_reflections = true;              // without a mirror, look for reflections on screen
// Set by AaaPlanarReflection.
uniform sampler2D reflection_texture : hint_default_black, filter_linear, repeat_disable;
uniform mat4 reflection_view_projection;
uniform float reflection_plane_y = -1000.0;
uniform float reflection_strength = 0.0;

uniform sampler2D screen_texture : hint_screen_texture, repeat_disable, filter_linear_mipmap;
uniform sampler2D depth_texture : hint_depth_texture, repeat_disable, filter_nearest;

varying vec3 world_pos;
varying float slope_variance;
varying float clear_share;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

vec3 scene_point(vec2 uv, mat4 inv_projection, mat4 inv_view) {
	float raw = max(texture(depth_texture, uv).r, 1e-7);
	vec4 view = inv_projection * vec4(uv * 2.0 - 1.0, raw, 1.0);
	return (inv_view * vec4(view.xyz / view.w, 1.0)).xyz;
}

vec2 to_screen(vec3 world, mat4 view_projection) {
	vec4 clip = view_projection * vec4(world, 1.0);
	return clip.xy / max(clip.w, 1e-4) * 0.5 + 0.5;
}

// Whether the scene at uv really lies under the water: not in front of it, not above it, not off the screen. The
// surface is level, so anything lower than it that the camera sees past the surface is submerged.
bool submerged(vec2 uv, vec3 point, float surface_y) {
	return point.y < surface_y - 0.0005 && all(greaterThan(uv, vec2(0.0))) && all(lessThan(uv, vec2(1.0)));
}

// Submerged with a pixel and a half to spare: multisampled silhouettes hold some of the thing in front.
bool well_submerged(vec2 uv, vec2 texel, float surface_y, mat4 inv_projection, mat4 inv_view) {
	return submerged(uv, scene_point(uv, inv_projection, inv_view), surface_y)
			&& scene_point(uv + texel * vec2(1.5, 1.5), inv_projection, inv_view).y < surface_y
			&& scene_point(uv + texel * vec2(-1.5, 1.5), inv_projection, inv_view).y < surface_y
			&& scene_point(uv + texel * vec2(1.5, -1.5), inv_projection, inv_view).y < surface_y
			&& scene_point(uv + texel * vec2(-1.5, -1.5), inv_projection, inv_view).y < surface_y;
}

// Where on screen the refracted ray lands. The ray is followed to the depth buffer. What it should show can be hidden
// (behind the pool's near edge, a thing in front, the frame's border): the shift then eases off over twice its own
// length toward the hidden region, so nothing in front smears in and there is no seam, only weaker refraction there.
vec2 refracted_uv(vec3 p, vec3 ray, vec2 here, vec2 texel, float straight_depth, mat4 inv_projection, mat4 inv_view, mat4 view_projection) {
	float along = straight_depth / -ray.y;
	for (int i = 0; i < 5; i++) {
		vec2 uv = to_screen(p + ray * along, view_projection);
		vec3 hit = scene_point(uv, inv_projection, inv_view);
		if (!submerged(uv, hit, p.y)) {
			break;
		}
		along = mix(along, clamp(dot(hit - p, ray), 0.0, 60.0), 0.8);
	}
	vec2 shift = to_screen(p + ray * along, view_projection) - here;
	if (length(shift / texel) < 0.25) {
		return here;
	}
	// Distance to the first hidden point ahead, in lengths of the shift, up to 2.
	float good = 0.0;
	float bad = 2.2;
	for (int i = 1; i <= 11; i++) {
		float t = 0.2 * float(i);
		if (!well_submerged(here + shift * t, texel, p.y, inv_projection, inv_view)) {
			bad = t;
			break;
		}
		good = t;
	}
	if (good < 2.1) {
		// A thin thing (a rail, a ball) has water showing on both sides of it: look round it, mirrored at its nearer
		// side, rather than bend everything behind it.
		vec2 hidden = here + shift * bad;
		vec2 sides = vec2(0.0);
		for (int i = 1; i <= 4; i++) {
			float reach = 0.004 * float(i * i);
			if (sides.x == 0.0 && well_submerged(hidden - vec2(reach, 0.0), texel, p.y, inv_projection, inv_view)) {
				sides.x = reach;
			}
			if (sides.y == 0.0 && well_submerged(hidden + vec2(reach, 0.0), texel, p.y, inv_projection, inv_view)) {
				sides.y = reach;
			}
		}
		if (sides.x > 0.0 && sides.y > 0.0) {
			vec2 wanted = here + shift;
			if (well_submerged(wanted, texel, p.y, inv_projection, inv_view)) {
				return wanted;
			}
			// Of the two sides take the one showing what lies nearest the ray's end: the same bottom, not another thing.
			vec3 end = p + ray * along;
			vec2 chosen = wanted;
			float nearest = 0.6;
			for (int way = -1; way <= 1; way += 2) {
				for (int i = 1; i <= 20; i++) {
					vec2 step_out = vec2(0.0035 * float(i * way), 0.0);
					if (well_submerged(wanted + step_out, texel, p.y, inv_projection, inv_view)) {
						vec2 at = wanted + step_out * 2.0;
						if (!well_submerged(at, texel, p.y, inv_projection, inv_view)) {
							at = wanted + step_out;
						}
						float miss = distance(scene_point(at, inv_projection, inv_view), end);
						if (miss < nearest) {
							nearest = miss;
							chosen = at;
						}
						break;
					}
				}
			}
			if (nearest < 0.6) {
				return chosen;
			}
		}
		for (int i = 0; i < 5; i++) {
			float middle = 0.5 * (good + bad);
			if (well_submerged(here + shift * middle, texel, p.y, inv_projection, inv_view)) {
				good = middle;
			} else {
				bad = middle;
			}
		}
	}
	float room = 0.5 * good;
	float ease = clamp(0.5 + 0.5 * (1.0 - room) / 0.1, 0.0, 1.0);
	float share = mix(1.0, room, ease) - 0.1 * ease * (1.0 - ease);
	return here + shift * min(share, 1.0);
}

// Reflections found on screen: rgb and confidence.
vec4 trace_screen(vec3 p, vec3 ray, mat4 inv_projection, mat4 inv_view, mat4 view_projection, vec3 eye) {
	float along = 0.04;
	float before = 0.0;
	for (int i = 0; i < 28; i++) {
		vec3 at = p + ray * along;
		vec2 uv = to_screen(at, view_projection);
		if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)))) {
			return vec4(0.0);
		}
		vec3 seen = scene_point(uv, inv_projection, inv_view);
		float behind = distance(at, eye) - distance(seen, eye);
		if (behind > 0.0 && seen.y > p.y) {
			if (behind > 0.15 + 1.5 * (along - before)) {
				return vec4(0.0);
			}
			for (int j = 0; j < 5; j++) {
				float middle = 0.5 * (before + along);
				uv = to_screen(p + ray * middle, view_projection);
				if (distance(p + ray * middle, eye) > distance(scene_point(uv, inv_projection, inv_view), eye)) {
					along = middle;
				} else {
					before = middle;
				}
			}
			vec3 found = scene_point(uv, inv_projection, inv_view);
			if (abs(distance(p + ray * along, eye) - distance(found, eye)) > 0.1 + 0.03 * along) {
				return vec4(0.0);  // passed behind something thin
			}
			vec2 border = min(uv, 1.0 - uv);
			return vec4(textureLod(screen_texture, uv, 0.0).rgb, smoothstep(0.0, 0.08, min(border.x, border.y)));
		}
		before = along;
		along = along * 1.24 + 0.03;
	}
	return vec4(0.0);
}

// Dust, pollen and skin grease that calm corners collect: x coverage of the pale haze, y of the grains in it.
vec2 film_cover(vec2 local, float pixel) {
	vec2 q = local - film_drift;
	vec2 warp = vec2(water_fbm(q * 1.1 + 3.0, 3), water_fbm(q * 1.1 + 11.0, 3)) - 0.45;
	float raft = water_fbm(q * 1.6 + 2.4 * warp, 5);
	vec2 wall = half_size - abs(local);
	float shelter = exp(-min(wall.x, wall.y) / 0.45) + 0.6 * exp(-length(wall) / 0.7);
	float cover = smoothstep(0.62, 0.8, raft + 0.24 * shelter + 0.16 * film - 0.08) * film;
	// Grains of 2 to 8 mm, replaced by their mean where a pixel cannot show them.
	float grains = 0.0;
	for (int i = 0; i < 2; i++) {
		float cell = i == 0 ? 0.004 : 0.011;
		vec2 g = q / cell + 5.0 * warp;
		vec2 id = floor(g);
		float size = 0.42 * water_hash(id + 3.3);
		vec2 centre = 0.5 + 0.3 * (vec2(water_hash(id), water_hash(id + 9.1)) - 0.5);
		float present = step(water_hash(id + 1.7), (i == 0 ? 0.5 : 0.12));
		float dot_cover = present * smoothstep(size, size * 0.5, length(fract(g) - centre));
		grains += mix(dot_cover, i == 0 ? 0.05 : 0.012, smoothstep(0.3, 1.0, pixel / cell));
	}
	return vec2(cover, clamp(cover * grains, 0.0, 1.0));
}

void fragment() {
	vec3 to_eye = normalize((INV_VIEW_MATRIX * vec4(VIEW, 0.0)).xyz);
	vec3 eye = INV_VIEW_MATRIX[3].xyz;
	mat4 view_projection = PROJECTION_MATRIX * VIEW_MATRIX;
	vec3 local = (water_from_world * vec4(world_pos, 1.0)).xyz;
	vec2 dx = dFdx(local.xz);
	vec2 dy = dFdy(local.xz);
	float pixel = sqrt(max(length(dx) * length(dy), 1e-10));

	vec2 cover = vec2(0.0);
	if (film > 0.0) {
		cover = film_cover(local.xz, pixel);
	}

	float lost;
	vec2 slope = water_slope(local.xz, dx, dy, lost);
	slope *= 1.0 - 0.6 * cover.x;  // a surface film damps ripples
	vec3 straight = scene_point(SCREEN_UV, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX);
	float straight_depth = max(world_pos.y - straight.y, 0.0);

	// The meniscus: water climbs a wall over about 3 mm and that curved edge catches light from elsewhere. Drawn at
	// least a pixel wide, fainter by as much as it is widened.
	mat3 to_local = mat3(water_from_world);
	vec2 wall_offset = (to_local * (straight - world_pos)).xz;
	float wall_distance = length(wall_offset);
	float width = max(0.003, 0.8 * pixel);
	float climb = meniscus * exp(-wall_distance / width) * sqrt(0.003 / width);
	slope += wall_offset / max(wall_distance, 1e-4) * 0.9 * climb;

	vec3 normal = normalize(transpose(to_local) * vec3(-slope.x, 1.0, -slope.y));
	// Facets that face away from the eye are hidden by nearer ones.
	float facing = dot(normal, to_eye);
	if (facing < 0.02) {
		normal = normalize(normal + to_eye * (0.02 - facing));
	}
	vec3 mirrored = reflect(-to_eye, normal);
	if (mirrored.y < 0.01) {  // would strike another ripple and leave upward after that
		mirrored.y = 0.02 - mirrored.y;
		mirrored = normalize(mirrored);
		normal = normalize(mirrored + to_eye);
	}
	float variance = lost + micro_roughness + 0.004 * cover.x;
	float fresnel = water_fresnel(dot(normal, to_eye));

	// Below: the bottom along the refracted ray.
	vec3 ray = refract(-to_eye, normal, 1.0 / WATER_IOR);
	vec3 flat_ray = refract(-to_eye, vec3(0.0, 1.0, 0.0), 1.0 / WATER_IOR);
	vec3 seen_ray = normalize(mix(-to_eye, ray, bend));
	vec2 texel = 1.0 / VIEWPORT_SIZE;
	vec2 uv = refracted_uv(world_pos, seen_ray, SCREEN_UV, texel, straight_depth, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, view_projection);
	vec3 bottom = scene_point(uv, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX);
	float depth = clamp(world_pos.y - bottom.y, 0.0, 200.0);
	float path = depth / max(-ray.y, 0.05);
	vec3 extinction = absorption + scattering;
	vec3 down = mix(vec3(1.0), exp(-(absorption + 0.5 * scattering) * depth * 1.15), downwelling);
	float haze = 1.0 - exp(-scattering.g * path);
	// Where a neighbouring texel belongs to something out of the water, take this texel alone.
	bool clean = true;
	for (int i = 0; i < 4; i++) {
		vec2 beside = uv + texel * vec2(i < 2 ? -0.75 : 0.75, i % 2 == 0 ? -0.75 : 0.75);
		clean = clean && scene_point(beside, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX).y < world_pos.y;
	}
	vec2 taken = clean ? uv : (floor(uv * VIEWPORT_SIZE) + 0.5) * texel;
	vec3 below = textureLod(screen_texture, taken, clean ? 3.5 * haze : 0.0).rgb * exp(-extinction * path) * down * submerged_gain;

	vec3 body = water_scatter_albedo(absorption, scattering, path, max(-ray.y, 0.05), 0.85) * submerged_gain;

	// Above: the planar mirror, looked up where each reflected ray meets a thing `reflection_distance` away.
	// Not in orthographic views: the engine's ray tracing surface cache captures materials that way, and a
	// screen-space image in EMISSION would be stored as light the water gives off.
	bool flat_view = PROJECTION_MATRIX[3][3] != 0.0;
	bool has_mirror = !flat_view && reflection_strength > 0.0 && abs(world_pos.y - reflection_plane_y) < 0.05;
	vec3 above = vec3(0.0);
	float found = 0.0;
	if (has_mirror) {
		float spread = sqrt(variance);
		for (int i = 0; i < 7; i++) {
			// A spiral over the slopes the pixel holds but cannot show.
			float r = i == 0 ? 0.0 : spread * sqrt(-2.0 * log(1.0 - (float(i) - 0.5) / 6.5));
			float turn = 2.39996 * float(i);
			vec3 facet = normalize(normal + vec3(cos(turn), 0.0, sin(turn)) * r);
			vec3 out_ray = reflect(-to_eye, facet);
			out_ray.y = max(abs(out_ray.y), 0.01);
			vec4 clip = reflection_view_projection * vec4(world_pos + out_ray * reflection_distance, 1.0);
			vec2 mirror_uv = clip.xy / max(clip.w, 1e-4) * vec2(0.5, -0.5) + 0.5;
			above += min(texture(reflection_texture, clamp(mirror_uv, 0.001, 0.999)).rgb, vec3(60.0)) / 7.0;
		}
		above *= reflection_strength;
		found = 1.0;
	} else if (!flat_view && screen_reflections) {
		vec4 hit = trace_screen(world_pos, mirrored, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, view_projection, eye);
		above = hit.rgb;
		found = hit.a;
	}

	float dust = clamp(0.16 * cover.x + 0.75 * cover.y, 0.0, 1.0);
	EMISSION = ((1.0 - fresnel) * below + fresnel * found * above) * (1.0 - dust);
	ALBEDO = mix((1.0 - fresnel) * body, film_color, dust);
	METALLIC = 0.0;
	// The engine adds the sky and probes for whatever neither mirror nor screen supplied, with Schlick's fit, up to a
	// fifth off for water. Its F0 (0.16 * SPECULAR^2) is chosen to give the exact value: below 0.0204 the engine
	// scales its whole term with F0, above that only the part that does not depend on the angle.
	float grazing = pow(1.0 - clamp(dot(normal, to_eye), 0.0, 1.0), 5.0);
	float schlick = mix(grazing, 1.0, 0.0204);
	float f0 = fresnel < schlick ? 0.0204 * fresnel / schlick : (fresnel - grazing) / (1.0 - grazing);
	SPECULAR = sqrt(f0 / 0.16 * (1.0 - found) * (1.0 - dust));
	ROUGHNESS = clamp(pow(2.0 * variance, 0.25), 0.02, 1.0);
	NORMAL = normalize((VIEW_MATRIX * vec4(normal, 0.0)).xyz);
	slope_variance = variance;
	clear_share = 1.0 - dust;
}

void light() {
	// Into the water: scattered light (ALBEDO is the water's own reflectance) and the film's.
	vec3 up = (VIEW_MATRIX * vec4(0.0, 1.0, 0.0, 0.0)).xyz;
	float falling = max(dot(up, LIGHT), 0.0);
	DIFFUSE_LIGHT += falling * (1.0 - water_fresnel(falling)) * ATTENUATION * LIGHT_COLOR / PI;
	// Off it: the glint of the sun's disc on the slopes this pixel holds (GGX, Smith visibility, exact Fresnel).
	vec3 middle = normalize(LIGHT + VIEW);
	float nh = max(dot(NORMAL, middle), 0.0);
	float nl = max(dot(NORMAL, LIGHT), 0.0);
	float nv = max(dot(NORMAL, VIEW), 0.01);
	float a2 = 2.0 * slope_variance + 0.00004;
	float d = nh * nh * (a2 - 1.0) + 1.0;
	float visibility = 0.5 / (nl * sqrt(nv * nv * (1.0 - a2) + a2) + nv * sqrt(nl * nl * (1.0 - a2) + a2) + 1e-5);
	float glint = a2 / (PI * d * d) * visibility * water_fresnel(dot(LIGHT, middle)) * nl;
	SPECULAR_LIGHT += glint * clear_share * SPECULAR_AMOUNT * ATTENUATION * LIGHT_COLOR;
}
