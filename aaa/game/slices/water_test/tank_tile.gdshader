// Glazed mosaic for the water test tank, above and below the waterline, and the plain things standing in it
// (tile_size 0): takes the water's caustics as sunlight and has a wet band where the water touches it.
shader_type spatial;

#include "res://materials/shaders/surface_common.gdshaderinc"
#include "res://addons/aaa_water/shaders/caustics.gdshaderinc"

uniform vec3 color_a : source_color = vec3(0.62, 0.72, 0.72);
uniform vec3 color_b : source_color = vec3(0.36, 0.55, 0.6);
uniform float accent_share : hint_range(0.0, 1.0) = 0.12;
uniform vec3 grout_color : source_color = vec3(0.5, 0.49, 0.45);
uniform float tile_size = 0.1;
uniform float glaze_roughness : hint_range(0.0, 1.0) = 0.16;
uniform float grime : hint_range(0.0, 1.0) = 0.35;
uniform float grain : hint_range(0.0, 1.0) = 0.0;  // streaks along Y, for wood
uniform float wet_height = 0.035;
// Keep only the part above (1) or below (-1) `cut_y`: a thing that pierces the water is drawn as two, the lower on
// the mirror's receiver layer.
uniform int keep_side = 0;
uniform float cut_y = 0.0;

varying vec3 world_pos;
varying vec3 world_normal;
varying float sun_focus;
varying float gloss;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	if (float(keep_side) * (world_pos.y - cut_y) < 0.0) {
		discard;
	}
	vec3 wn = normalize(world_normal);
	vec3 albedo = color_a;
	float rough = glaze_roughness;
	vec3 n = wn;
	float dirt = fbm3(world_pos * 1.3 + 4.0, 4);
	if (tile_size > 0.0) {
		vec2 uv = box_project(world_pos, wn) / tile_size;
		vec2 id = floor(uv);
		vec2 in_tile = fract(uv) - 0.5;
		vec2 px = fwidth(uv);
		vec2 to_edge = 0.5 - abs(in_tile);
		float pick = hash21(id + 3.0);
		albedo = mix(color_a, color_b, step(1.0 - accent_share, pick));
		albedo *= 0.88 + 0.2 * hash21(id + 17.0);
		// Grout 2.5 mm wide, averaged over the pixel.
		float half_joint = 0.00125 / tile_size;
		vec2 joint = clamp((half_joint + px * 0.5 - to_edge) / max(px, vec2(1e-4)), 0.0, 1.0) * min(vec2(1.0), 2.0 * half_joint / max(px, vec2(1e-4)) + 0.6);
		float grout = max(joint.x, joint.y) * smoothstep(1.2, 0.3, max(px.x, px.y));
		grout = mix(grout, 4.0 * half_joint, smoothstep(0.3, 1.2, max(px.x, px.y)));
		albedo = mix(albedo, grout_color * (0.55 + 0.6 * dirt), grout);
		rough = mix(rough, 0.85, grout);
		// Each tile sits a little crooked and its edges are rounded.
		vec2 lean = (hash22(id) - 0.5) * 0.02 + sign(in_tile) * smoothstep(0.05, 0.0, to_edge) * 0.25 * smoothstep(0.5, 0.1, max(px.x, px.y));
		vec3 a = abs(wn);
		vec3 tangent = (a.y >= a.x && a.y >= a.z) || a.z > a.x ? vec3(1.0, 0.0, 0.0) : vec3(0.0, 0.0, 1.0);
		vec3 other = a.y >= a.x && a.y >= a.z ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
		n = normalize(wn + tangent * lean.x + other * lean.y);
	} else if (grain > 0.0) {
		float ring = fbm3(world_pos * vec3(38.0, 1.6, 38.0), 4);
		albedo *= mix(1.0, 0.35 + 1.3 * ring, grain);
	}
	float stain = grime * smoothstep(0.42, 0.75, dirt);
	albedo *= mix(vec3(1.0), vec3(0.62, 0.58, 0.46), stain);
	rough = mix(rough, 0.6, stain);

	// Water stains the wall where it stands and keeps a narrow band above it wet.
	float wet = caustics_wet_band(world_pos, wet_height);
	albedo *= mix(1.0, tile_size > 0.0 ? 0.82 : 0.5, wet);
	rough = mix(rough, 0.05, wet);

	sun_focus = caustics_focus(world_pos);
	// Under water a glaze barely shines: glass against water reflects a tenth of what it does against air.
	gloss = caustics_depth(world_pos) > 0.0 ? 0.1 : 1.0;
	SPECULAR = 0.5 * sqrt(gloss);
	ALBEDO = albedo;
	ROUGHNESS = rough;
	NORMAL = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
}

void light() {
	float focus = LIGHT_IS_DIRECTIONAL ? sun_focus : 1.0;
	float nl = max(dot(NORMAL, LIGHT), 0.0);
	DIFFUSE_LIGHT += nl * ATTENUATION * LIGHT_COLOR / PI * focus;
	vec3 middle = normalize(LIGHT + VIEW);
	float nh = max(dot(NORMAL, middle), 0.0);
	float nv = max(dot(NORMAL, VIEW), 0.01);
	float a2 = max(pow(ROUGHNESS, 4.0), 0.0004);
	float d = nh * nh * (a2 - 1.0) + 1.0;
	float fresnel = 0.04 + 0.96 * pow(1.0 - max(dot(LIGHT, middle), 0.0), 5.0);
	SPECULAR_LIGHT += a2 / (PI * d * d) * 0.25 / mix(nl * nv, 1.0, a2) * fresnel * gloss * nl * ATTENUATION * LIGHT_COLOR;
}
