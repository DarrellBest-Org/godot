shader_type spatial;
render_mode diffuse_lambert, specular_schlick_ggx;
// Woven or knitted cloth: threads up close, fuzz that glows at grazing angles (Estevez and Kulla, "Production Friendly
// Microfacet Sheen BRDF", 2017), light that wraps a little around soft folds and shines through thin fabric.
//
// The weave is mapped by the mesh's rest position (three-way projection), so clothes from a scan need no UVs. Skinned
// clothes should bake that position into CUSTOM0, or set use_uv.

uniform vec4 albedo_tint : source_color = vec4(0.17, 0.175, 0.19, 1.0);
uniform sampler2D weave_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
/** Red: thread height, which darkens the gaps between threads. */
uniform sampler2D weave_height : hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float weave_strength : hint_range(0.0, 2.0) = 0.8;
/** Width of one repeat of the weave texture, in metres. */
uniform float weave_size = 0.012;
uniform bool use_uv = false;
uniform float roughness : hint_range(0.0, 1.0) = 0.85;
uniform vec4 fuzz_tint : source_color = vec4(0.45, 0.46, 0.5, 1.0);
uniform float fuzz : hint_range(0.0, 1.0) = 0.35;
uniform float fuzz_roughness : hint_range(0.1, 1.0) = 0.45;
/** Faded patches, as cotton gets from washing. */
uniform float wear : hint_range(0.0, 1.0) = 0.1;

/** What sewing left on it, from sew.py: hems, stitches, seams and ribs. Its UVs are metres (use_uv). */
uniform sampler2D stitches : hint_default_transparent, filter_linear_mipmap_anisotropic, repeat_disable;
/** How many metres wide that map is; 0 for a cloth without one. */
uniform float stitches_size = 0.0;
uniform float stitches_strength : hint_range(0.0, 2.0) = 1.0;

/** Set by AaaClothMotion: which points of its net each vertex goes with, and how far those moved and turned. */
uniform bool netted = false;
uniform sampler2D net_shares : filter_nearest, repeat_disable;
uniform sampler2D net_moves : filter_nearest, repeat_disable;
uniform float net_share = 1.0;

varying vec3 rest;
varying vec3 rest_normal;

void vertex() {
	rest = VERTEX;
	rest_normal = NORMAL;
	if (netted) {
		int number = int(round(UV2.x * 256.0)) + int(round(UV2.y * 256.0)) * 256;
		vec4 held = texelFetch(net_shares, ivec2(number % 2048, number / 2048), 0);
		vec3 moved = vec3(0.0);
		vec3 turned = vec3(0.0);
		float all = 0.0;
		for (int k = 0; k < 4; k++) {
			float share = fract(held[k]);
			int point = int(held[k]);
			vec3 turn = texelFetch(net_moves, ivec2(point, 1), 0).xyz;
			// Each point takes what is around it along as it turns, which makes one even surface of them.
			moved += share * (texelFetch(net_moves, ivec2(point, 0), 0).xyz + cross(turn, VERTEX - texelFetch(net_moves, ivec2(point, 2), 0).xyz));
			turned += share * turn;
			all += share;
		}
		VERTEX += net_share * moved / max(all, 1e-6);
		turned *= net_share / max(all, 1e-6);
		NORMAL = normalize(NORMAL + cross(turned, NORMAL));
		TANGENT = normalize(TANGENT + cross(turned, TANGENT));
		BINORMAL = normalize(BINORMAL + cross(turned, BINORMAL));
	}
}

float hash(vec3 p) {
	p = fract(p * 0.3183099 + 0.1);
	p *= 17.0;
	return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
}

float blotch(vec3 p) {
	vec3 cell = floor(p);
	vec3 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(mix(hash(cell), hash(cell + vec3(1, 0, 0)), f.x), mix(hash(cell + vec3(0, 1, 0)), hash(cell + vec3(1, 1, 0)), f.x), f.y),
			mix(mix(hash(cell + vec3(0, 0, 1)), hash(cell + vec3(1, 0, 1)), f.x), mix(hash(cell + vec3(0, 1, 1)), hash(cell + vec3(1, 1, 1)), f.x), f.y), f.z);
}

void fragment() {
	vec3 bump;
	float height;
	if (use_uv) {
		vec2 at = UV / weave_size;
		// Threads about as small as a pixel would beat against the pixels and draw wavy stripes.
		vec2 step = max(abs(dFdx(at)), abs(dFdy(at)));
		float seen = 1.0 - smoothstep(0.015, 0.05, max(step.x, step.y));
		vec2 slope = (texture(weave_normal, at).xy * 2.0 - 1.0) * weave_strength * seen;
		bump = normalize(TANGENT * slope.x + BINORMAL * slope.y + NORMAL);
		height = mix(textureLod(weave_height, at, 20.0).r, texture(weave_height, at).r, seen);
	} else {
		vec3 n = normalize(rest_normal);
		vec3 share = pow(abs(n), vec3(6.0));
		share /= share.x + share.y + share.z;
		vec3 p = rest / weave_size;
		vec2 sx = (texture(weave_normal, p.zy).xy * 2.0 - 1.0) * weave_strength;
		vec2 sy = (texture(weave_normal, p.xz).xy * 2.0 - 1.0) * weave_strength;
		vec2 sz = (texture(weave_normal, p.xy).xy * 2.0 - 1.0) * weave_strength;
		vec3 tilt = vec3(0.0, sx.y, sx.x) * share.x + vec3(sy.x, 0.0, sy.y) * share.y + vec3(sz.x, sz.y, 0.0) * share.z;
		bump = normalize(NORMAL + (VIEW_MATRIX * MODEL_MATRIX * vec4(tilt, 0.0)).xyz);
		height = texture(weave_height, p.zy).r * share.x + texture(weave_height, p.xz).r * share.y + texture(weave_height, p.xy).r * share.z;
	}
	float deep = 0.0;
	if (stitches_size > 0.0) {
		vec3 sewn = texture(stitches, UV / stitches_size).rgb;
		vec2 slope = (sewn.xy * 2.0 - 1.0) * 0.6 * stitches_strength;
		bump = normalize(bump + TANGENT * slope.x + BINORMAL * slope.y);
		deep = (1.0 - sewn.b) * stitches_strength;
	}
	float patches = blotch(rest * 38.0) * 0.6 + blotch(rest * 210.0) * 0.4;
	NORMAL = bump;
	ALBEDO = albedo_tint.rgb * mix(0.9, 1.25, height) * (1.0 + wear * (patches * 2.0 - 1.0));
	// Fuzz catches the sky too: a share of the ambient light at grazing angles.
	float edge = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 3.0);
	ALBEDO = mix(ALBEDO, fuzz_tint.rgb, fuzz * (0.1 + 0.35 * edge));
	ALBEDO *= 1.0 - 0.55 * deep;
	ROUGHNESS = roughness;
	SPECULAR = 0.25;
	AO = mix(0.85, 1.0, height) * (1.0 - 0.5 * deep);
}

void light() {
	float nl = dot(NORMAL, LIGHT);
	float facing = max(nl, 0.0);
	float wrapped = max((nl + 0.15) / (1.15 * 1.15), 0.0);
	DIFFUSE_LIGHT += wrapped / PI * ATTENUATION * LIGHT_COLOR;
	vec3 h = normalize(LIGHT + VIEW);
	float nh = clamp(dot(NORMAL, h), 0.0, 1.0);
	float nv = max(dot(NORMAL, VIEW), 0.02);
	float inverse = 1.0 / fuzz_roughness;
	float spread = (2.0 + inverse) * pow(max(1.0 - nh * nh, 1e-4), inverse * 0.5) / TAU;
	float visible = 1.0 / (4.0 * (facing + nv - facing * nv));
	SPECULAR_LIGHT += fuzz * fuzz_tint.rgb * spread * visible * facing * ATTENUATION * LIGHT_COLOR;
}
