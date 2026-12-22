// Glazed ceramic tile: the worn-tile surface (addons/aaa_render/shaders/tile_surface.gdshaderinc: uneven setting, chips,
// cracks, missing tiles over mortar, grime that follows the wear volume), a photographed stain layer, and puddles.
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/tile_surface.gdshaderinc"

uniform float wetness : hint_range(0.0, 1.0) = 0.0;
// A photographed stain layer (a scan's albedo, e.g. a stained plaster wall): its colour relative to
// stain_reference multiplies the tile, so real grime, rust bleed and mould patterns sit on the glaze.
uniform sampler2D stain_map : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_stain_map = false;
uniform float stain_map_size_m = 3.0;
uniform vec3 stain_reference : source_color = vec3(0.86, 0.8, 0.7);
uniform float stain_strength : hint_range(0.0, 1.5) = 0.8;
// Test hook for the reference-comparison checks: adds to the final roughness. Leave at 0.
uniform float roughness_bias = 0.0;

// Planar reflection (set each frame by an AaaPlanarReflection node): the mirror camera's image, its
// view-projection, the plane's height and the strength. Only puddles on that plane use it.
uniform sampler2D reflection_texture : hint_default_black, filter_linear, repeat_disable;
uniform mat4 reflection_view_projection;
uniform float reflection_plane_y = -1000.0;
uniform float reflection_strength = 0.0;

varying vec3 world_pos;

// The mirror is HDR: the sun's disc can overflow half floats. Clamp, and drop NaN, before it is lit.
vec3 mirror_sample(vec2 uv) {
	vec3 c = texture(reflection_texture, uv).rgb;
	if (any(isnan(c))) {
		return vec3(0.0);
	}
	return min(c, vec3(32.0));
}
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

// surface_common's fbm2 and puddles, each octave fading to its mean as a pixel comes to cover its cells
// (`reach`: units of p under a pixel).
float fbm2_filtered(vec2 p, int octaves, float reach) {
	float sum = 0.0;
	float amp = 0.5;
	for (int i = 0; i < octaves; i++) {
		float keep = band_keep(reach);
		sum += amp * (keep > 0.0 ? mix(0.5, value_noise2(p), keep) : 0.5);
		p = p * 2.03 + vec2(17.1, 9.7);
		reach *= 2.03;
		amp *= 0.5;
	}
	return sum;
}

// The puddles' shapes over the pixel: up to four looks along the way it is stretched (`longways`, the metres it covers
// that way), so a floor near the horizon keeps its puddles instead of one grey average.
vec2 puddles_filtered(vec3 at, vec3 normal, float amount, float reach, vec3 longways) {
	if (surface_filter <= 0.0) {
		return puddles(at, normal, amount);
	}
	int looks = reach > 0.12 ? 4 : 1;
	reach /= float(looks);
	float level = mix(0.78, 0.42, clamp(amount, 0.0, 1.0));
	// The shore is as wide as the field's change across a look (its slope is about 0.4 a metre).
	float soft = reach * 0.2;
	vec2 wet = vec2(0.0);
	for (int i = 0; i < looks; i++) {
		vec2 here = at.xz + longways.xz * ((float(i) + 0.5) / float(looks) - 0.5);
		float field = fbm2_filtered(here * 0.42 + vec2(3.1, 8.4), 4, reach * 0.42)
				+ 0.18 * mix(0.5, value_noise2(here * 2.7), band_keep(reach * 2.7));
		wet += vec2(smoothstep(level - soft, level + 0.035 + soft, field),
				smoothstep(level - 0.14 - soft, level + 0.02 + soft, field));
	}
	return wet / float(looks) * smoothstep(0.7, 0.95, normal.y) * step(0.001, amount);
}

void fragment() {
	vec3 wn = normalize(world_normal);
	vec3 to_eye = normalize(CAMERA_POSITION_WORLD - world_pos);
	TileSurface tile = tile_surface(world_pos, wn, to_eye);
	vec3 albedo = tile.albedo;
	float rough = tile.roughness;

	if (use_stain_map) {
		ScanFrame frame = scan_frame(world_pos, wn, stain_map_size_m);
		vec3 stain = scan_texture(stain_map, frame.uv).rgb / stain_reference;
		float dark = clamp(1.0 - dot(stain, vec3(0.333)), 0.0, 1.0);
		albedo *= mix(vec3(1.0), clamp(stain, 0.0, 1.3), stain_strength);
		rough = mix(rough, 0.85, dark * stain_strength);
	}

	// Standing water collects where the sky (leaks, open roof) reaches the floor.
	vec3 reach3 = pixel_reach3(world_pos);  // metres of floor under the pixel
	float reach = max(reach3.x, max(reach3.y, reach3.z));
	vec3 along_x = dFdx(world_pos);
	vec3 along_y = dFdy(world_pos);
	vec3 longways = dot(along_x, along_x) > dot(along_y, along_y) ? along_x : along_y;
	vec2 wet = puddles_filtered(world_pos, wn, clamp(wetness + 0.7 * wear_at(world_pos, wn).sky, 0.0, 1.0), reach, longways);
	apply_wetness(wet, mix(0.15, 0.9, tile.porosity), albedo, rough);

	NORMAL = normalize(mat3(VIEW_MATRIX) * mix(tile.normal, wn, wet.x));

	// Standing water on the mirror's plane reflects the scene through the planar mirror (Schlick, water F0
	// 0.02), and its own specular is turned down there so the sky probe does not add a second reflection.
	// Orthographic views skip it: the engine's ray tracing surface cache captures the material that way, and a
	// screen-space mirror in EMISSION would be stored as light the floor gives off.
	float mirrored = 0.0;
	if (PROJECTION_MATRIX[3][3] == 0.0 && reflection_strength > 0.0 && wet.x > 0.0 && abs(world_pos.y - reflection_plane_y) < 0.05) {
		vec4 clip = reflection_view_projection * vec4(world_pos, 1.0);
		if (clip.w > 0.0) {
			vec2 ripple = vec2(value_noise2(world_pos.xz * 9.0), value_noise2(world_pos.xz * 9.0 + 17.0)) - 0.5;
			ripple *= band_keep(reach * 9.0);
			vec2 mirror_uv = clip.xy / clip.w * vec2(0.5, -0.5) + 0.5 + ripple * 0.004;
			float facing = clamp(dot(normalize(NORMAL), normalize(VIEW)), 0.0, 1.0);
			float fresnel = 0.02 + 0.98 * pow(1.0 - facing, 5.0);
			mirrored = wet.x;
			EMISSION = mirror_sample(mirror_uv) * fresnel * mirrored * reflection_strength;
			albedo *= mix(1.0, 0.5, mirrored);
		}
	}

	ALBEDO = albedo;
	ROUGHNESS = clamp(rough + roughness_bias, 0.02, 1.0);
	METALLIC = 0.0;
	SPECULAR = mix(0.5, 0.0, mirrored);
}
