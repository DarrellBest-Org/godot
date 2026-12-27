// Two photographed surfaces, one coated on the other: paint on iron, limewash on plaster, varnish on timber. The coat
// is lost in patches, first where a surface wears (outside edges, run-off, damp junctions, from the wear volume), and
// its broken rim has a height, a shadow line and a stained halo. Everything is laid in world space, so kit pieces
// line up. A scan with a direction (bricks, boards) sets `structured`: it is then laid straight, never rotated to
// hide its repeat. Scans come from aaa_assets.json.
shader_type spatial;

#include "surface_common.gdshaderinc"
#include "res://addons/aaa_render/shaders/wear.gdshaderinc"
#include "res://addons/aaa_render/shaders/wall_marks.gdshaderinc"

group_uniforms under;
uniform sampler2D under_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D under_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D under_arm : filter_linear_mipmap_anisotropic, repeat_enable;  // r AO, g roughness, b metal
uniform float under_size_m = 2.0;
uniform vec3 under_tint : source_color = vec3(1.0);
uniform float under_brightness : hint_range(0.1, 3.0) = 1.0;
uniform float under_normal_strength : hint_range(0.0, 3.0) = 1.0;
uniform bool structured = false;
uniform bool turned = false;  // the scan's V runs along the surface's U (boards that run level)

group_uniforms coat;
uniform float coat_amount : hint_range(0.0, 1.0) = 1.0;  // 0 shows only the surface below
uniform sampler2D coat_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D coat_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D coat_arm : filter_linear_mipmap_anisotropic, repeat_enable;
uniform float coat_size_m = 2.0;
uniform vec3 coat_color : source_color = vec3(0.6);  // the scan gives the variation, this the colour
uniform float coat_contrast : hint_range(0.0, 2.0) = 1.0;
uniform float coat_normal_strength : hint_range(0.0, 3.0) = 0.6;
uniform float coat_roughness : hint_range(0.0, 1.0) = 0.6;
uniform float coat_thickness_mm : hint_range(0.0, 5.0) = 0.6;
// A second colour below a line, as public rooms were painted; its line is ruled at `band_top` meters.
uniform float band_top = -100.0;
uniform vec3 band_color : source_color = vec3(0.3, 0.45, 0.4);

group_uniforms loss;
uniform float loss : hint_range(0.0, 1.0) = 0.3;
uniform float loss_scale = 1.2;  // patches per meter
uniform vec3 loss_stretch = vec3(1.0, 0.7, 1.0);
uniform vec3 halo_color : source_color = vec3(0.35, 0.2, 0.1);  // what bleeds out round a broken patch
uniform float halo : hint_range(0.0, 1.0) = 0.3;

group_uniforms grime;
uniform float dirt : hint_range(0.0, 1.0) = 0.4;
uniform vec3 dirt_color : source_color = vec3(0.16, 0.13, 0.1);
uniform float porosity : hint_range(0.0, 1.0) = 0.5;

group_uniforms marks;  // on walls: fine cracks and the tide lines of old damp (wall_marks.gdshaderinc)
uniform float cracks : hint_range(0.0, 1.0) = 0.0;
uniform float damp : hint_range(0.0, 1.0) = 0.0;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

vec4 laid(sampler2D map, vec2 uv, bool straight) {
	return straight ? texture(map, uv) : scan_texture(map, uv);
}

vec3 laid_normal(sampler2D map, vec2 uv, ScanFrame frame, vec3 wn, float strength, bool straight) {
	vec3 n = laid(map, uv, straight).xyz * 2.0 - 1.0;
	n.xy *= vec2(strength, strength);
	n.z = max(sqrt(clamp(1.0 - dot(n.xy, n.xy), 0.0, 1.0)), 0.05);
	if (turned && straight) {
		n.xy = vec2(n.y, n.x);
	}
	return normalize(frame.tangent * n.x + frame.bitangent * n.y + wn * n.z);
}

void fragment() {
	vec3 wn = normalize(world_normal);
	// Walls that face each other across a passage must not mirror one another: each facing starts elsewhere in the scan.
	vec3 facing_shift = vec3(round(wn.z) * 3.7, 0.0, round(wn.x) * 3.7);
	ScanFrame below = scan_frame(world_pos + facing_shift, wn, under_size_m);
	ScanFrame above = scan_frame(world_pos + facing_shift, wn, coat_size_m);
	vec2 under_uv = turned ? below.uv.yx : below.uv;
	Wear wear = wear_at(world_pos, wn);
	float wall = 1.0 - abs(wn.y);
	float broad = fbm3(world_pos * 0.45 + 7.0, 3);

	// --- the surface below ---
	vec3 albedo = laid(under_albedo, under_uv, structured).rgb * under_tint * under_brightness;
	vec3 arm = laid(under_arm, under_uv, structured).rgb;
	vec3 n = laid_normal(under_normal, under_uv, below, wn, under_normal_strength, structured);
	float rough = arm.g;
	float metal = arm.b;
	float ao = arm.r;

	// --- the coat ---
	vec3 p = world_pos * loss_stretch * loss_scale;
	float field = fbm3(p + 31.0, 5) * 1.03 + 0.14 * (fbm3(p * 7.0, 3) - 0.44);
	field += 0.16 * wear.edge + 0.12 * wear.runoff + 0.07 * wear.crevice;
	float limit = mix(0.86, 0.22, loss);
	float pixel = max(fwidth(field), 0.004);
	float coat = coat_amount * (1.0 - smoothstep(limit - pixel, limit + pixel, field));
	vec3 paint_photo = scan_texture(coat_albedo, above.uv).rgb;
	vec3 paint_mean = textureLod(coat_albedo, vec2(0.5), 12.0).rgb;
	vec3 variation = mix(vec3(1.0), paint_photo / max(paint_mean, vec3(0.02)), coat_contrast);
	float line = band_top + 0.004 * (value_noise3(world_pos * 40.0) - 0.5);
	vec3 colour = world_pos.y < line ? band_color : coat_color;
	vec3 paint = colour * clamp(variation, 0.0, 2.2) * (0.86 + 0.28 * broad);
	vec3 paint_arm = scan_texture(coat_arm, above.uv).rgb;
	vec3 paint_n = laid_normal(coat_normal, above.uv, above, wn, coat_normal_strength, false);
	// Round a broken patch the coat is stained by what is below, and lifts: a dark line under its rim.
	float near = smoothstep(limit - 0.05, limit, field);
	paint = mix(paint, paint * halo_color * 2.4, near * halo);
	float rim = smoothstep(limit + 0.022, limit, field) * smoothstep(limit - 0.004, limit, field);
	albedo *= 1.0 - 0.45 * rim * step(0.01, coat_amount);

	albedo = mix(albedo, paint, coat);
	rough = mix(rough, clamp(coat_roughness * (0.7 + 0.6 * paint_arm.g), 0.05, 1.0), coat);
	metal = mix(metal, 0.0, coat);
	ao = mix(ao, paint_arm.r, coat);
	n = normalize(mix(n, paint_n, coat));

	// --- years of dirt ---
	// On walls it runs down in streaks. The photo's own light and dark breaks its edge, so it never reads as a cloud.
	vec3 fall = mix(vec3(1.1), vec3(3.2, 0.35, 3.2), wall);
	float grain = dot(variation - 1.0, vec3(0.333));
	float dust = smoothstep(0.5, 0.66, fbm3(world_pos * fall + 3.0, 5) + 0.2 * wear.crevice - 0.35 * grain);
	albedo = mix(albedo, albedo * mix(vec3(1.0), dirt_color * 3.0, 0.8), dirt * dust);
	float settled = smoothstep(0.6, 0.95, wn.y) * (0.5 + 0.5 * value_noise3(world_pos * 9.0));
	albedo = mix(albedo, vec3(0.20, 0.17, 0.13), settled * dirt);
	rough = mix(rough, 0.95, max(settled, dust * 0.5) * dirt);
	wear_apply(wear, world_pos, wn, porosity, albedo, rough);
	if (cracks + damp > 0.0 && wall > 0.5) {
		vec2 facing = normalize(wn.xz);
		vec2 on_wall = vec2(dot(world_pos.xz, vec2(-facing.y, facing.x)), world_pos.y);
		float mark_pixel = max(length(dFdx(on_wall)), length(dFdy(on_wall)));
		// Walls that face each other must not mirror their marks.
		float seed = 2.0 + dot(round(facing), vec2(1.0, 0.37));
		wall_marks_apply(wall_marks(on_wall, mark_pixel, cracks, damp, wear.runoff, seed), porosity, albedo, rough);
	}

	vec3 view_n = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
	NORMAL = bump_normal(VERTEX, view_n, coat * coat_thickness_mm * 0.001);
	// Black vertices sit inside a crack (crack_shade.gd): hardly any light gets in, and nothing to reflect.
	float open = COLOR.r;
	ALBEDO = albedo * mix(0.1, 1.0, open);
	ROUGHNESS = clamp(rough, 0.03, 1.0);
	METALLIC = metal * open;
	SPECULAR = 0.5 * open;
	AO = ao * open;
	AO_LIGHT_AFFECT = 0.3;
}
