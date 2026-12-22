shader_type spatial;
render_mode specular_schlick_ggx;
// Teeth, gums, tongue and the lining of the mouth: wet, and moved by the face rig.
//
// All of it is one mesh or two; the face kit's polygon and vertex numbers, the same in every head, say which tissue a spot
// is. Patterns are drawn where the flesh was at rest, so they stay on it when the jaw moves. Light comes in only through
// the lips, which are followed on the rig: every spot sees as much sky as the opening leaves it, and the lips' shadow is
// worked out from them, as shadow maps are too coarse for a mouth. Those still hold everything else off.
// The colours are those of blender/character/portrait_reference.py: keep them equal.

#include "res://addons/aaa_character/shaders/rig.gdshaderinc"

uniform bool enamel = false;
/** Where this mesh stands in the head: scanned heads have their teeth pushed back. */
uniform vec3 set_back = vec3(0.0);

group_uniforms tongue;
uniform vec3 tongue_colour : source_color = vec3(0.72, 0.4, 0.38);
/** The pale coat on the middle of its back. */
uniform vec3 coat_colour : source_color = vec3(0.76, 0.55, 0.51);
uniform vec3 papilla_colour : source_color = vec3(0.7, 0.27, 0.27);

group_uniforms flesh;
uniform vec3 gum_colour : source_color = vec3(0.77, 0.47, 0.45);
/** The looser, redder flesh away from the teeth. */
uniform vec3 mucosa_colour : source_color = vec3(0.66, 0.28, 0.27);
uniform vec3 lining_colour : source_color = vec3(0.64, 0.31, 0.28);
uniform float flesh_roughness : hint_range(0.0, 1.0) = 0.2;

group_uniforms teeth;
uniform vec3 enamel_colour : source_color = vec3(0.87, 0.83, 0.75);
uniform vec3 neck_colour : source_color = vec3(0.82, 0.71, 0.55);
/** The see-through edge of the front teeth. */
uniform vec3 tip_colour : source_color = vec3(0.79, 0.8, 0.79);
uniform float enamel_roughness : hint_range(0.0, 1.0) = 0.12;

group_uniforms light;
/** Light that reaches a spot by way of the flesh around it, red from its way: share of what comes in at that depth. */
uniform vec3 bounce = vec3(0.75, 0.42, 0.3);
/** Light through the lips themselves, right behind them. */
uniform vec3 glow = vec3(0.55, 0.33, 0.25);
/** How far light creeps round into the shade in flesh. */
uniform vec3 creep = vec3(0.35, 0.12, 0.08);
/** Width of the lips' half shadow as a share of the distance to them: a lamp's size over how far away it is. */
uniform float lamp_size : hint_range(0.0, 0.5) = 0.06;

// Numbers of the face kit. Polygons: gums start after the lining and the eye sockets, the tongue comes last in them.
const float SOCKETS_POLYGON = 13226.0;
const float GUMS_POLYGON = 14034.0;
const float TONGUE_POLYGON = 16579.0;
// Vertices: corners of the lips, middle of the upper and lower lip where they meet, upper lip half way to the corners;
// tips of upper and lower teeth.
const ivec4 LIPS = ivec4(5702, 6207, 5533, 5517);
const ivec2 HALF_WAY = ivec2(5711, 6216);
const ivec4 TIPS = ivec4(18150, 20176, 17099, 19286);
const int STEPS = 5;
const vec3 FLESH_SCATTER = vec3(0.0024, 0.0014, 0.0011);
const vec3 ENAMEL_SCATTER = vec3(0.0016);

varying vec3 rest;
varying vec3 tissue;  // tongue, lining, eye socket
varying vec3 place;  // in the head, moved
varying vec3 facing;
varying flat mat3 to_head;
varying flat vec3 lip_right;
varying flat vec3 lip_left;
varying flat vec3 lip_upper;
varying flat vec3 lip_lower;
varying flat vec3 lip_half_right;
varying flat vec3 lip_half_left;
varying flat vec4 bite;  // how high and how far forward the teeth meet at rest: front, back
varying flat vec4 tips;  // the same of the upper teeth and the lower teeth, moved: front in xy, back in zw (heights)
varying flat vec3 arch;  // of the teeth: how far forward its front and back are, and half its width at the back
varying vec3 redder;  // what the ambient light has over the lamps' colour

vec3 at_rest(int vertex) {
	return texelFetch(rig_rest, rig_texel(vertex), 0).xyz;
}

void vertex() {
	rest = VERTEX;
	float polygon = floor(UV2.x * 0.5 + 0.25);
	tissue.x = step(TONGUE_POLYGON, polygon);
	tissue.y = 1.0 - step(GUMS_POLYGON, polygon);
	tissue.z = tissue.y * step(SOCKETS_POLYGON, polygon);
	rig_mesh(UV2.x, UV2.y, CUSTOM0.x, VERTEX, NORMAL);
	place = VERTEX + set_back;
	facing = NORMAL;
	to_head = inverse(mat3(MODELVIEW_MATRIX));
	lip_right = at_rest(LIPS.x) + rig_move(LIPS.x, 0).xyz;
	lip_left = at_rest(LIPS.y) + rig_move(LIPS.y, 0).xyz;
	lip_upper = at_rest(LIPS.z) + rig_move(LIPS.z, 0).xyz;
	lip_lower = at_rest(LIPS.w) + rig_move(LIPS.w, 0).xyz;
	lip_half_right = at_rest(HALF_WAY.x) + rig_move(HALF_WAY.x, 0).xyz;
	lip_half_left = at_rest(HALF_WAY.y) + rig_move(HALF_WAY.y, 0).xyz;
	vec3 front = at_rest(TIPS.x);
	vec3 back = at_rest(TIPS.z);
	arch = vec3(front.z, back.z, abs(back.x)) + vec3(set_back.zz, 0.0);
	tips = vec4(front.y + rig_move(TIPS.x, 0).y, at_rest(TIPS.y).y + rig_move(TIPS.y, 0).y,
			back.y + rig_move(TIPS.z, 0).y, at_rest(TIPS.w).y + rig_move(TIPS.w, 0).y);
	bite = vec4(0.5 * (at_rest(TIPS.x) + at_rest(TIPS.y)).yz, 0.5 * (at_rest(TIPS.z) + at_rest(TIPS.w)).yz);
}

vec3 hash(vec3 cell) {
	uvec3 q = uvec3(ivec3(cell) + 4096) * uvec3(1597334673u, 3812015801u, 2798796415u);
	uint mixed = (q.x ^ q.y ^ q.z) * 1597334673u;
	return vec3((uvec3(mixed, mixed * 2246822519u, mixed * 3266489917u) >> uvec3(8u)) & uvec3(0xffffu)) / 65535.0;
}

/** Smooth noise, 0 to 1. */
float noise(vec3 at) {
	vec3 cell = floor(at);
	vec3 f = at - cell;
	f = f * f * (3.0 - 2.0 * f);
	float sum = 0.0;
	for (int i = 0; i < 8; i++) {
		vec3 corner = vec3(float(i & 1), float((i >> 1) & 1), float(i >> 2));
		vec3 share = mix(1.0 - f, f, corner);
		sum += share.x * share.y * share.z * hash(cell + corner).x;
	}
	return sum;
}

/** Distance to the nearest of points strewn one to a cell. */
float strewn(vec3 at) {
	vec3 cell = floor(at);
	float nearest = 1.0;
	for (int i = 0; i < 27; i++) {
		vec3 other = cell + vec3(float(i % 3), float((i / 3) % 3), float(i / 9)) - 1.0;
		nearest = min(nearest, distance(at, other + hash(other)));
	}
	return nearest;
}

/** The edges of the lips at `x`, -1 at one corner to 1 at the other. */
void lips(float x, out vec3 upper, out vec3 lower) {
	vec3 corner = x < 0.0 ? lip_right : lip_left;
	float out_ = abs(x);
	lower = mix(lip_lower, corner, vec3(1.0, out_ * out_, out_ * out_ * out_));
	vec3 half_way = x < 0.0 ? lip_half_right : lip_half_left;
	float bend = clamp(out_ * 2.0 - 1.0, 0.0, 1.0);
	upper = mix(mix(lip_upper, half_way, min(out_ * 2.0, 1.0)), corner, vec3(1.0, bend * bend * bend, bend * bend));
	upper.x = lower.x = mix(lip_right.x, lip_left.x, 0.5 * x + 0.5);
}

/** Share of the sky that light on a spot can come from: strips of the opening, each a small disc of sky. In x for the
 *  spot's normal, in y for a normal straight out of the mouth. */
vec2 sky_seen(vec3 at, vec3 normal) {
	vec2 sum = vec2(0.0);
	float wide = distance(lip_right, lip_left) / float(STEPS);
	for (int i = 0; i < STEPS; i++) {
		vec3 upper, lower;
		lips((float(i) + 0.5) / float(STEPS) * 2.0 - 1.0, upper, lower);
		vec3 open = upper - lower;
		vec3 ahead = normalize(vec3(0.0, -open.z, max(open.y, 0.0001)));
		vec3 way = lower + open * clamp(dot(at - lower, open) / max(dot(open, open), 1e-9), 0.15, 0.85) - at;
		way += ahead * max(0.001 - dot(way, ahead), 0.0);  // in front of the lips is as good as between them
		float far = dot(way, way);
		way /= sqrt(far);
		float area = wide * max(open.y, 0.0);
		sum += area / (PI * far + area) * dot(way, ahead) * vec2(max(dot(way, normal), 0.0), max(way.z, 0.0));
	}
	return min(sum, 1.0);
}

/** How much of a cone of light around `way`, `spread` wide, passes between the lips. `scatter` (m) blurs the shadow's
 *  edge for each colour, as light does that travels through flesh. */
vec3 through_lips(vec3 at, vec3 way, float spread, vec3 scatter) {
	vec3 upper, lower, hit;
	// The opening is curved: find where the ray goes out by the rule of false position.
	vec2 ends = vec2(0.0, max(max(lip_upper.z, lip_lower.z) - at.z, 0.0) / max(way.z, 0.05));
	vec2 off = vec2(-1.0, 0.0);
	float far = ends.y;
	for (int i = 0; i < 6; i++) {
		hit = at + way * far;
		lips(clamp((hit.x - lip_right.x) / (lip_left.x - lip_right.x) * 2.0 - 1.0, -1.0, 1.0), upper, lower);
		float up = clamp((hit.y - lower.y) / max(upper.y - lower.y, 0.0001), 0.0, 1.0);
		float past = hit.z - mix(lower.z, upper.z, up);
		if (past < 0.0) {
			ends.x = far;
			off.x = past;
		} else {
			ends.y = far;
			off.y = past;
		}
		far = off.x == -1.0 ? 0.5 * far : mix(ends.x, ends.y, clamp(off.x / min(off.x - off.y, -1e-7), 0.05, 0.95));
	}
	vec3 soft = 0.0003 + scatter + 0.5 * spread * far;
	hit = at + way * far;
	float inside = min(min(upper.y - hit.y, hit.y - lower.y), min(hit.x - lip_right.x, lip_left.x - hit.x));
	return smoothstep(-soft, soft, vec3(inside)) * smoothstep(0.0, 0.1, way.z);
}

/** The same between the rows of teeth, for flesh behind them. */
float through_teeth(vec3 at, vec3 way, float spread) {
	float bend = (arch.x - arch.y) / (arch.z * arch.z);
	float behind = arch.x - bend * at.x * at.x - at.z;
	// at.z + way.z t = arch.x - bend (at.x + way.x t)^2
	float a = bend * way.x * way.x;
	float b = way.z + 2.0 * bend * at.x * way.x;
	float far = 2.0 * max(behind, 0.0) / max(b + sqrt(max(b * b + 4.0 * a * behind, 0.0)), 0.001);
	vec3 hit = at + way * far;
	vec2 row = mix(tips.zw, tips.xy, clamp((hit.z - arch.y) / (arch.x - arch.y), 0.0, 1.0));
	float soft = 0.0008 + 0.5 * spread * far;
	float inside = smoothstep(-soft, soft, min(row.x - hit.y, hit.y - row.y));
	return mix(1.0, inside, smoothstep(0.003, 0.006, behind));
}

void fragment() {
	// Pattern finer than a pixel only flickers.
	float pixel = length(fwidth(rest));
	float along = clamp((rest.z - bite.w) / (bite.y - bite.w), 0.0, 1.2);
	float off_bite = abs(rest.y - mix(bite.z, bite.x, along));
	float height = 0.0;
	vec3 colour;
	if (enamel) {
		colour = mix(enamel_colour, neck_colour, smoothstep(0.003, 0.0095, off_bite));
		colour = mix(colour, tip_colour, 0.6 * smoothstep(0.002, 0.0, off_bite) * smoothstep(0.082, 0.09, rest.z));
		height = 0.00012 * noise(rest / 0.004);
		ROUGHNESS = enamel_roughness;
		SPECULAR = 0.58;
	} else {
		colour = mix(gum_colour, mucosa_colour, smoothstep(0.011, 0.018, off_bite));
		colour = mix(colour, lining_colour, tissue.y);
		height = 0.0004 * noise(rest / 0.004);
		if (tissue.x > 0.0) {
			float coat = smoothstep(0.088, 0.068, rest.z) * smoothstep(0.014, 0.004, abs(rest.x));
			coat *= mix(0.3, 1.0, smoothstep(0.3, 0.7, noise(rest / 0.003)));
			float dots = smoothstep(0.32, 0.16, strewn(rest / 0.0016)) * tissue.x;
			colour = mix(colour, mix(mix(tongue_colour, coat_colour, coat), papilla_colour, 0.25 * dots), tissue.x);
			height += 0.00005 * dots + 0.0003 * tissue.x * noise(rest / 0.0005) * smoothstep(0.0005, 0.0002, pixel);
		}
		ROUGHNESS = flesh_roughness + 0.1 * tissue.x;
		SPECULAR = 0.35;
	}

	// Tilt the normal by the slope of the height over the surface.
	vec3 right = dFdx(VERTEX);
	vec3 down = dFdy(VERTEX);
	vec3 r1 = cross(down, NORMAL);
	vec3 r2 = cross(NORMAL, right);
	float det = dot(right, r1);
	vec3 slope = sign(det) * (dFdx(height) * r1 + dFdy(height) * r2);
	NORMAL = normalize(abs(det) * NORMAL - slope);

	vec2 seen = sky_seen(place, normalize(facing));
	vec3 round_about = bounce * pow(seen.y, 0.75);  // more even than the light itself
	vec3 upper, lower;
	lips(clamp((place.x - lip_right.x) / (lip_left.x - lip_right.x) * 2.0 - 1.0, -1.0, 1.0), upper, lower);
	round_about += (enamel ? 0.5 : 1.0 - 0.75 * tissue.y) * glow * exp(-max(upper.z - place.z, 0.0) / 0.012);
	vec3 light_in = mix(seen.x + round_about, vec3(0.05), tissue.z);
	AO = min(max(light_in.r, 0.001), 1.0);
	redder = light_in / max(light_in.r, 0.001);
	SPECULAR *= through_lips(place, to_head * reflect(-VIEW, NORMAL), 0.6, vec3(0.0)).x;
	ALBEDO = colour * redder;
}

void light() {
	vec3 middle = normalize(LIGHT + VIEW);
	float lit = dot(NORMAL, LIGHT);
	float seen = max(dot(NORMAL, VIEW), 0.001);
	vec3 scatter = enamel ? ENAMEL_SCATTER : FLESH_SCATTER;
	vec3 reached = ATTENUATION * (1.0 - tissue.z) * through_lips(place, to_head * LIGHT, lamp_size, scatter);
	if (!enamel) {
		reached *= through_teeth(place, to_head * LIGHT, lamp_size);
	}
	vec3 creeping = enamel ? 0.4 * creep.rrr : creep;
	vec3 soft = max(lit + creeping, 0.0) / ((1.0 + creeping) * (1.0 + creeping));
	DIFFUSE_LIGHT += soft / PI * reached * LIGHT_COLOR / redder;

	lit = max(lit, 0.0);
	float a = ROUGHNESS * ROUGHNESS;
	float spread = dot(NORMAL, middle) * dot(NORMAL, middle) * (a * a - 1.0) + 1.0;
	float shine = a * a / (PI * spread * spread) * 0.5 / max(mix(2.0 * lit * seen, lit + seen, a), 0.001);
	float edge = pow(1.0 - max(dot(LIGHT, middle), 0.0), 5.0);
	SPECULAR_LIGHT += shine * lit * mix(enamel ? 0.05 : 0.028, 1.0, edge) * reached * LIGHT_COLOR * SPECULAR_AMOUNT;
}
