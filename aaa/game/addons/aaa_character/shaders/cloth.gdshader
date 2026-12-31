shader_type spatial;
render_mode diffuse_lambert, specular_schlick_ggx, cull_disabled;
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

/** 1: the diagonal ribs of wool twill, for coats and suits, instead of the weave texture. Needs use_uv. */
uniform float twill : hint_range(0.0, 1.0) = 0.0;
/** Metres from one rib to the next. */
uniform float twill_size = 0.0021;
/** What is seen from inside; alpha 0 is the cloth itself, 1 a smooth lining of this colour. */
uniform vec4 lining : source_color = vec4(0.1, 0.1, 0.1, 0.0);
/** Of the buttons, where the stitches' map has an alpha of 0. */
uniform vec4 button_tint : source_color = vec4(0.09, 0.06, 0.045, 1.0);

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
varying float fuzzy;  // how much of the fuzz a place has: buttons and the lining have none

/** Turns a direction about an axis as long as the angle is wide. */
vec3 turned_by(vec3 turn, vec3 way) {
	float angle = length(turn);
	vec3 axis = turn / max(angle, 1e-6);
	return way * cos(angle) + cross(axis, way) * sin(angle) + axis * dot(axis, way) * (1.0 - cos(angle));
}

void vertex() {
	rest = VERTEX;
	rest_normal = NORMAL;
	if (netted) {
		int number = int(round(UV2.x * 256.0)) + int(round(UV2.y * 256.0)) * 256;
		vec4 held;
		vec3 moved = vec3(0.0);
		vec3 turned = vec3(0.0);
		float all = 0.0;
		for (int k = 0; k < 8; k++) {
			if (k % 4 == 0) {
				int at = number * 2 + k / 4;
				held = texelFetch(net_shares, ivec2(at % 2048, at / 2048), 0);
			}
			float share = fract(held[k % 4]);
			if (share == 0.0) {
				break;
			}
			int point = int(held[k % 4]);
			vec3 turn = texelFetch(net_moves, ivec2(point, 1), 0).xyz;
			// Each point takes what is around it along as it turns, which makes one even surface of them.
			vec3 from = VERTEX - texelFetch(net_moves, ivec2(point, 2), 0).xyz;
			moved += share * (texelFetch(net_moves, ivec2(point, 0), 0).xyz + turned_by(turn, from) - from);
			turned += share * turn;
			all += share;
		}
		VERTEX += net_share * moved / max(all, 1e-6);
		turned *= net_share / max(all, 1e-6);
		NORMAL = normalize(turned_by(turned, NORMAL));
		TANGENT = normalize(turned_by(turned, TANGENT));
		BINORMAL = normalize(turned_by(turned, BINORMAL));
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
	vec3 plain = NORMAL;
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
		if (twill > 0.0) {
			// Ribs run up to the right; every thread that crosses them is a small bead on them.
			vec2 thread = UV / twill_size;
			vec2 wide = max(abs(dFdx(thread)), abs(dFdy(thread)));
			float close = 1.0 - smoothstep(0.15, 0.45, max(wide.x, wide.y));
			float across = TAU * (thread.x + 0.8 * thread.y);
			float along = TAU * 2.0 * (thread.x - 0.8 * thread.y);
			float bead = 0.75 + 0.25 * cos(along);
			vec2 lean = -sin(across) * bead * vec2(0.42, -0.34) * close * weave_strength;
			bump = normalize(mix(bump, normalize(NORMAL + TANGENT * lean.x + BINORMAL * lean.y), twill));
			// Wool is spun from fibres of slightly different shades.
			float fibres = (blotch(vec3(UV, 0.3) * 1100.0) - 0.5) * close + (blotch(vec3(UV, 0.7) * 320.0) - 0.5) * 0.5;
			height = mix(height, 0.5 + 0.32 * cos(across) * bead * close + 0.45 * fibres, twill);
		}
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
	float hard = 0.0;
	float inside = FRONT_FACING ? 0.0 : lining.a;
	if (stitches_size > 0.0) {
		vec4 sewn = texture(stitches, UV / stitches_size);
		hard = step(sewn.a, 0.5);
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
	ALBEDO = mix(ALBEDO, lining.rgb, inside);
	ALBEDO = mix(ALBEDO, button_tint.rgb, hard);
	NORMAL = normalize(mix(NORMAL, plain, max(inside, hard)));
	ROUGHNESS = mix(mix(roughness, 0.5, inside), 0.32, hard);
	SPECULAR = mix(0.25, 0.5, max(inside, hard));
	AO = mix(mix(0.85, 1.0, height) * (1.0 - 0.5 * deep), 1.0, hard);
	fuzzy = 1.0 - max(inside, hard);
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
	SPECULAR_LIGHT += fuzzy * fuzz * fuzz_tint.rgb * spread * visible * facing * ATTENUATION * LIGHT_COLOR;
}
