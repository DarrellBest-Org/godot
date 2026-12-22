// Fine cracks and damp tide marks for any painted, plastered or concrete wall or ceiling, in world space: no
// textures, no unwrapping. Call wall_damage() with the world position, the normal and the wear sample the shader
// already has (wear_at(); a neutral one is fine), then wall_damage_apply(), or blend the fields yourself.
//
// Cracks run along the borders of warped cells, only where a slow field lets them, so they start and stop; finer ones
// branch off beside them. Damp is a field that run-off (wear volume) and corners raise: inside it the wall is darker,
// and its rim keeps the brown line of salts a drying stain leaves, with an older, wider one outside.

#include "res://addons/aaa_render/shaders/wear.gdshaderinc"

group_uniforms wall_damage;
uniform float crack_amount : hint_range(0.0, 1.0) = 0.0;
// Meters between the main cracks, and how wide the widest one opens.
uniform float crack_spacing : hint_range(0.2, 4.0) = 1.3;
uniform float crack_width : hint_range(0.0002, 0.01) = 0.0022;
uniform float crack_depth : hint_range(0.0, 0.03) = 0.006;
uniform float damp_amount : hint_range(0.0, 1.0) = 0.0;
// Meters across a typical stain; stains hang down, so they are taller than wide.
uniform float damp_size : hint_range(0.2, 6.0) = 1.4;
uniform vec3 damp_color : source_color = vec3(0.66, 0.60, 0.50);
uniform vec3 damp_rim_color : source_color = vec3(0.52, 0.37, 0.21);
group_uniforms;

struct WallDamage {
	float crack; // 0..1: how much of this pixel is open crack
	float depth; // meters below the surface, 0 outside cracks
	float damp;  // 0..1: inside a stain
	float rim;   // 0..1: on the line a stain left when it dried
};

float wall_fbm(vec2 p) {
	return wear_noise(p) * 0.55 + wear_noise(p * 2.13 + 7.7) * 0.28 + wear_noise(p * 4.37 + 3.1) * 0.17;
}

// Position on the wall in meters, offset per wall so that facing walls differ. Down is -y on walls.
vec2 wall_plane(vec3 world_pos, vec3 n) {
	vec3 a = abs(n);
	bool level = a.y >= a.x && a.y >= a.z;
	bool side = !level && a.x >= a.z;
	vec2 p = level ? world_pos.xz : (side ? world_pos.zy : world_pos.xy);
	float along = level ? world_pos.y : (side ? world_pos.x : world_pos.z);
	float facing = level ? n.y : (side ? n.x : n.z);
	float slice = floor((along + 0.137) / 0.6) + (facing < 0.0 ? 0.5 : 0.0);
	return p + vec2(fract(slice * 0.618 + 0.2) * 40.0, 0.0);
}

// Distance (in cells) to the nearest border between random cells.
float wall_cell_border(vec2 p) {
	vec2 base = floor(p);
	vec2 f = p - base;
	vec2 nearest = vec2(0.0);
	float best = 8.0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 o = vec2(float(x), float(y));
			vec2 r = o + vec2(wear_hash(base + o), wear_hash(base + o + 57.1)) - f;
			float d = dot(r, r);
			if (d < best) {
				best = d;
				nearest = r;
			}
		}
	}
	float border = 8.0;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			vec2 o = vec2(float(x), float(y));
			vec2 r = o + vec2(wear_hash(base + o), wear_hash(base + o + 57.1)) - f;
			vec2 between = r - nearest;
			if (dot(between, between) > 1e-5) {
				border = min(border, dot(0.5 * (nearest + r), normalize(between)));
			}
		}
	}
	return border;
}

// Share of a pixel (pixel: its size in meters) a crack of this half width covers, at this distance from its middle.
float wall_crack_cover(float distance_m, float half_width, float pixel) {
	float reach = max(pixel, 1e-5);
	return smoothstep(half_width + reach, max(half_width - reach, 0.0), distance_m) * min(1.0, 2.0 * half_width / reach);
}

WallDamage wall_damage(vec3 world_pos, vec3 world_normal, Wear w) {
	WallDamage d = WallDamage(0.0, 0.0, 0.0, 0.0);
	vec3 n = normalize(world_normal);
	vec2 p = wall_plane(world_pos, n);
	float pixel = max(length(dFdx(world_pos)), length(dFdy(world_pos)));

	if (crack_amount > 0.0) {
		// Bent at arm's length and ragged at a finger's width.
		vec2 bend = vec2(wall_fbm(p * 1.7), wall_fbm(p * 1.7 + 31.0)) - 0.5;
		vec2 ragged = vec2(wall_fbm(p * 17.0 + 5.0), wall_fbm(p * 17.0 + 47.0)) - 0.5;
		vec2 q = p + bend * 0.55 * crack_spacing + ragged * 0.05;
		float field = wall_fbm(p * 0.55 / crack_spacing + 11.0) + 0.12 * (w.edge + w.runoff);
		float open = smoothstep(0.0, 0.16, field - mix(0.72, 0.30, crack_amount));
		float along = 0.35 + 0.65 * wear_noise(p * 5.0 + 71.0);
		float main_line = wall_cell_border(q / crack_spacing) * crack_spacing;
		float half_width = 0.5 * crack_width * open * along;
		d.crack = wall_crack_cover(main_line, half_width, pixel) * step(1e-6, half_width);
		// Hairlines beside an open crack.
		float beside = open * smoothstep(0.22 * crack_spacing, 0.0, main_line);
		if (beside > 0.0) {
			float fine_line = wall_cell_border(q * 4.3 / crack_spacing + 19.0) * crack_spacing / 4.3;
			float fine_width = 0.5 * crack_width * 0.35 * beside * along;
			d.crack = max(d.crack, wall_crack_cover(fine_line, fine_width, pixel) * 0.8);
		}
		d.depth = d.crack * crack_depth * open;
	}

	if (damp_amount > 0.0) {
		// Narrow fingers reach down from a stain, wide ones across it: the field is stretched along the height.
		vec2 s = p * vec2(1.0, abs(n.y) > 0.7 ? 1.0 : 0.45) / damp_size;
		float field = wall_fbm(s * 1.4 + 3.0) + (wall_fbm(p * 9.0) - 0.5) * 0.07;
		field += 0.30 * w.runoff + 0.10 * w.crevice;
		float level = field - mix(0.86, 0.42, damp_amount);
		// 0.01 of the field is some 1 to 3 cm of wall.
		d.damp = smoothstep(0.0, 0.05, level);
		float soft = 0.006 + pixel * 0.7 / damp_size;
		float fresh = smoothstep(-soft, 0.0, level) * smoothstep(0.030, 0.004, level);
		float older = level + 0.055 + 0.03 * (wear_noise(p * 2.0) - 0.5);
		float old_rim = smoothstep(-soft, 0.0, older) * smoothstep(0.022, 0.003, older);
		d.rim = max(fresh, old_rim * 0.45) * (0.45 + 0.55 * wear_noise(p * 3.3 + 23.0));
	}
	return d;
}

// porosity 0 (oil paint, glaze) .. 1 (bare plaster, concrete) scales how dark damp gets.
void wall_damage_apply(WallDamage d, float porosity, inout vec3 albedo, inout float roughness) {
	albedo *= mix(vec3(1.0), damp_color, d.damp * mix(0.6, 1.0, porosity));
	albedo *= mix(vec3(1.0), damp_rim_color, d.rim);
	albedo *= 1.0 - 0.85 * d.crack;
	roughness = mix(roughness, max(roughness, 0.95), max(d.crack, d.rim * 0.5));
}
