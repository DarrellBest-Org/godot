shader_type spatial;
render_mode cull_disabled, skip_vertex_transform, diffuse_lambert, specular_schlick_ggx;
// Hair as real strands (AaaHair builds the mesh): each is a ribbon turned to the camera, lit as the glass-like fibre it is.
//
// Light: d'Eon's and Karis's fits of Marschner's fibre model ("Physically Based Hair Shading in Unreal", 2016).
// R bounces off the cuticle (white, shifted to the tip), TT goes through (the glow of backlit hair), TRT bounces inside (the
// coloured second highlight), and light passed from hair to hair fills in as soft diffuse.
//
// Strands thinner than a pixel would crawl. They are widened to `min_pixels` and the same share of them is dropped,
// so the hair covers the same area with fewer, steadier strands the farther it is.

#include "res://addons/aaa_character/shaders/rig.gdshaderinc"

/** Scales every strand's colour; the strands carry their own in vertex colour. */
uniform vec4 tint : source_color = vec4(1.0);
/** Thickness at the root, in metres. A scalp hair is 0.00005 to 0.0001. */
uniform float width = 0.00008;
/** Tip width over root width. */
uniform float taper : hint_range(0.0, 1.0) = 0.35;
uniform float min_pixels : hint_range(0.0, 3.0) = 0.45;
/** Lowest share of strands left when most are thinner than a pixel. */
uniform float min_share : hint_range(0.0, 1.0) = 0.05;
/** Strands thinner than this many pixels are not drawn at all: for down, which should fade out rather than turn into sparkle. */
uniform float hide_below : hint_range(0.0, 1.0) = 0.0;
uniform float roughness : hint_range(0.05, 1.0) = 0.32;
uniform float specular : hint_range(0.0, 2.0) = 1.0;
/** Light through the strands from behind. */
uniform float backlight : hint_range(0.0, 2.0) = 1.0;
/** Light passed between strands: high for thick pale hair. */
uniform float scatter : hint_range(0.0, 2.0) = 1.0;
/** How much of that light goes on the way it came: 0 to all sides alike, 1 mostly forward, so that hair glows in its own
 * colour with a lamp behind it and is darker with the lamp behind the viewer. */
uniform float forward : hint_range(0.0, 1.0) = 0.0;
/** Darkens the roots, where the hair shades itself. */
uniform float root_shade : hint_range(0.0, 1.0) = 0.3;
/** Melanin that sun and washing have not yet taken from hair that has just grown: darker, redder roots. */
uniform float root_pigment : hint_range(0.0, 3.0) = 0.0;
/** How far from the skin, in metres, that has faded; in shorter hair, over half its length if that is less. */
uniform float root_reach : hint_range(0.001, 0.3) = 0.1;
/** How much hair hides the hair under it. Without it all of it is lit alike, and looks thin however much there is. */
uniform float depth_shade : hint_range(0.0, 1.0) = 1.0;
/** Light that goes on through the hair in front, each strand giving it more of the hair's colour: warm, not black, inside. */
uniform float pass_through : hint_range(0.0, 1.0) = 0.9;
/** Share of the strands that cast shadows. Light goes through real hair; solid strands would shade each other too much. */
uniform float shadow_share : hint_range(0.0, 1.0) = 0.25;
/** How far outside the hair, in metres, shadows of other things are looked up. */
uniform float shadow_lift : hint_range(0.0, 0.1) = 0.012;
/** How far light from the sky is passed on between strands: 0 a single strand's colour, 1 that of a head of hair. */
uniform float sky_scatter : hint_range(0.0, 1.0) = 0.9;

/** Hair that moves (AaaHairMotion): for each strand the three guides that it goes with and in the fraction their shares, and
 * how each point of a guide has turned (a quaternion) and moved, and the skin or cloth under it: the way off that and in w how
 * far along that way it lies. */
uniform bool guided = false;
uniform highp sampler2D guide_shares : filter_nearest, repeat_disable;
uniform highp sampler2D guide_turns : filter_linear, repeat_disable;
uniform highp sampler2D guide_shifts : filter_linear, repeat_disable;
uniform highp sampler2D guide_grounds : filter_linear, repeat_disable;
uniform float guide_share = 1.0;  // less for hair that is far away: 0 is as it was combed
uniform int guide_count = 1;
uniform int guide_points = 1;
uniform int strand_points = 1;

varying vec3 along;  // view-space direction root to tip
varying float rise;  // 0 root, 1 tip
varying float away;  // metres from the root
varying vec4 open;  // the light that reaches here through the hair about it: from all round, and the way it comes (view space)
varying flat float strand;
varying flat float stands_for;  // how many strands this one is drawn for, 1 or more
varying flat vec3 pigment;
varying vec3 skin;  // view-space normal of the skin under the root
varying vec3 outward;  // view space, off the head: the skin's near the root, the way to the open further on
varying float led;  // 0 at the root, 1 where the strand is so far from it that the skin there says nothing of this place

vec3 turned(vec4 q, vec3 v) {
	return v + 2.0 * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

/** Takes a point of a strand, and the directions there, along with its guides. */
void follow_guides(int number, float up, inout vec3 point, inout vec3 way, inout vec3 normal, inout vec3 to_light, inout float clear) {
	vec4 shares = texelFetch(guide_shares, ivec2(number % 2048, number / 2048), 0);
	up = min(0.001 * floor(shares.w) + 2.0 * fract(shares.w) * up, 1.0);  // the stretch of the guide that it runs along
	float at = (up * float(guide_points - 1) + 0.5) / float(guide_points);
	vec3 place = vec3(0.0);
	vec4 all = vec4(0.0);
	vec4 ground = vec4(0.0);
	float whole = 0.0;
	for (int k = 0; k < 3; k++) {
		float share = fract(shares[k]);
		vec2 uv = vec2(at, (floor(shares[k]) + 0.5) / float(guide_count));
		vec4 turn = textureLod(guide_turns, uv, 0.0);
		turn /= max(length(turn), 1e-6);
		place += share * (turned(turn, point) + textureLod(guide_shifts, uv, 0.0).xyz);
		all += share * (dot(turn, all) < 0.0 ? -turn : turn);
		ground += share * textureLod(guide_grounds, uv, 0.0);
		whole += share;
	}
	if (whole <= 0.0) {  // a strand that no guide leads stays as it was combed
		return;
	}
	place /= whole;
	// Its guides stay off skin and clothes, but it may hang deeper than they do. Not all at one height, or a lock lies flat.
	float over = length(ground.xyz);
	if (over > 1e-3) {
		float deep = (0.001 + 0.004 * fract(float(number) * 0.618034)) - (dot(ground.xyz, place) - ground.w) / over;
		place += ground.xyz / over * max(deep, 0.0) * min(over / whole, 1.0);
	}
	place = mix(point, place, guide_share);
	all = normalize(mix(vec4(0.0, 0.0, 0.0, all.w < 0.0 ? -1.0 : 1.0), all / max(length(all), 1e-6), guide_share));
	// The light was worked out for hair as it is combed. Hair that has left its place has less over it, on the whole.
	float gone = smoothstep(0.01, 0.06, distance(place, point));
	clear = mix(clear, pow(clear, 0.65), gone);
	to_light *= 1.0 - 0.5 * gone;
	point = place;
	way = turned(all, way);
	normal = turned(all, normal);
	to_light = turned(all, to_light);
}

void vertex() {
	// UV.x: side of the ribbon, - or +, times the strands that this one was built for. UV.y: 0 root to 1 tip. UV2.x: random per strand,
	// UV2.y: the rig triangle it stands on. NORMAL: the skin's under it. CUSTOM0: from the root here.
	// TANGENT: the strand's direction.
	vec3 direction = TANGENT;
	rig_strand(UV2.y, CUSTOM0.xyz, VERTEX, direction, NORMAL);
	vec3 to_light = CUSTOM1.xyz;
	float clear = COLOR.a;
	if (guided) {
		follow_guides(VERTEX_ID / (2 * strand_points), UV.y, VERTEX, direction, NORMAL, to_light, clear);
	}
	vec3 centre = (MODELVIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
	along = normalize((MODELVIEW_MATRIX * vec4(direction, 0.0)).xyz);
	rise = UV.y;
	away = length(CUSTOM0.xyz);
	strand = UV2.x;
	bool orthogonal = PROJECTION_MATRIX[3][3] > 0.5;
	vec3 to_eye = orthogonal ? vec3(0.0, 0.0, 1.0) : normalize(-centre);
	vec3 side = cross(along, to_eye);
	float across = length(side);
	side = across > 1e-4 ? side / across : vec3(1.0, 0.0, 0.0);
	// By the distance and not the depth, as the engine picks the level of detail: the same strands are then left out by both, and
	// turning the camera changes none. Towards the edge of a wide view they are drawn a little wider than they have to be.
	float metres_per_pixel = 2.0 * (orthogonal ? 1.0 : max(length(centre), 1e-4)) / (abs(PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE.y);
	float wanted = width * length(MODEL_MATRIX[0].xyz);
	float built_for = max(abs(UV.x), 1.0);
	float drawn = max(wanted * built_for, metres_per_pixel * min_pixels);
	float share = max(wanted * built_for / drawn, min(min_share * built_for, 1.0));
	stands_for = built_for / share;
	// Dropped strands shrink away over a band instead of vanishing at once.
	float kept = smoothstep(0.0, 0.08, share * 1.08 - UV2.x);
	kept *= hide_below > 0.0 ? smoothstep(hide_below, 2.0 * hide_below, wanted / metres_per_pixel) : 1.0;
	if (IN_SHADOW_PASS) {
		kept *= step(fract(UV2.x * 97.0), shadow_share);
	}
	centre += side * sign(UV.x) * 0.5 * drawn * mix(1.0, taper, UV.y * UV.y) * kept;
	VERTEX = centre;
	NORMAL = normalize((MODELVIEW_MATRIX * vec4(NORMAL, 0.0)).xyz);
	skin = NORMAL;
	open = vec4(clear, mat3(MODELVIEW_MATRIX) * to_light / length(MODEL_MATRIX[0].xyz));
	led = smoothstep(0.02, 0.06, away) * smoothstep(0.0, 0.02, length(open.yzw));
	outward = normalize(mix(skin, open.yzw / max(length(open.yzw), 1e-4), led) + 1e-4 * skin);
	pigment = pow(COLOR.rgb, vec3(2.2)) * tint.rgb;  // kept in sRGB so 8 bits are enough for black hair
}

/** The strand's colour here. */
vec3 grown(float up, float from_root) {
	float bleached = max(smoothstep(0.0, 0.5, up), smoothstep(0.0, root_reach, from_root));
	// What it takes of red, green and blue, set by eye beside path-traced hair. Melanin's own (0.4, 0.7, 1.4) turns blond copper.
	const vec3 MELANIN = vec3(1.0, 1.13, 1.3);
	vec3 colour = pigment * exp(-root_pigment * (1.0 - bleached) * MELANIN);
	return colour * mix(1.0 - root_shade, 1.0, smoothstep(0.0, 0.5, up));
}

/** The colour light has once it has gone from hair to hair: paler than one hair's, but nothing comes back out of black. */
vec3 passed_on(vec3 colour) {
	return sqrt(colour) * colour / (colour + 0.01);
}

/** Light left after the hair on its way, of which a share ``clear`` met none: what met some went on from strand to strand
 * (the forward half of Zinke's dual scattering, 2008; the number of strands met is -log(clear)). */
vec3 through_hair(float clear, vec3 colour) {
	clear = clamp(clear, 0.004, 1.0);
	vec3 once = pow(colour, vec3(0.35));  // left of light after one strand, whichever way it leaves
	vec3 left = clear + (1.0 - clear) * pass_through * pow(vec3(clear), -log(once));
	return mix(vec3(1.0), left, depth_shade);
}

void fragment() {
	vec3 t = normalize(along);
	vec3 round = normalize(VIEW - t * dot(VIEW, t));
	vec3 colour = grown(rise, away);
	// Only the light from the sky uses ALBEDO; it comes from all sides and is passed on from strand to strand.
	ALBEDO = mix(colour, passed_on(colour), sky_scatter) * through_hair(open.x, clamp(colour, vec3(0.002), vec3(0.98)));
	NORMAL = normalize(mix(round, outward, 0.6));
	// What the hair itself hides is known already. Shadow maps are asked from outside it, or single strands would draw
	// hard lines on their neighbours.
	LIGHT_VERTEX = VERTEX + normalize(open.yzw + outward) * shadow_lift;
	ROUGHNESS = 0.75;
	SPECULAR = 0.2;
}

float lobe(float width_, float x) {
	return exp(-0.5 * x * x / (width_ * width_)) / (sqrt(TAU) * width_);
}

float schlick(float f0, float c) {
	return f0 + (1.0 - f0) * pow(1.0 - clamp(c, 0.0, 1.0), 5.0);
}

void light() {
	vec3 t = normalize(along);
	vec3 colour = clamp(grown(rise, away), vec3(0.002), vec3(0.98));
	float sin_l = clamp(dot(t, LIGHT), -1.0, 1.0);
	float sin_v = clamp(dot(t, VIEW), -1.0, 1.0);
	float cos_d = cos(0.5 * abs(asin(sin_v) - asin(sin_l)));
	vec3 lp = LIGHT - sin_l * t;
	vec3 vp = VIEW - sin_v * t;
	float cos_phi = dot(lp, vp) * inversesqrt(dot(lp, lp) * dot(vp, vp) + 1e-4);
	float cos_half = sqrt(clamp(0.5 + 0.5 * cos_phi, 0.0, 1.0));
	float vl = dot(VIEW, LIGHT);
	// Scales lie a little differently on each strand. One drawn for many shines as wide as all of them do together.
	const float SCALES = 0.08;
	float alone = 1.0 / stands_for;
	float beta = roughness * roughness;
	beta = sqrt(beta * beta + (1.0 - alone) * SCALES * SCALES);
	float jitter = (strand - 0.5) * SCALES * alone;
	const float SHIFT = 0.035;

	// R
	float sin_sum = sin_l + sin_v + jitter;
	float n_r = 0.25 * cos_half * schlick(0.0465, sqrt(clamp(0.5 + 0.5 * vl, 0.0, 1.0)));
	vec3 fibre = vec3(lobe(beta * 1.4142 * cos_half + 0.02, sin_sum + 2.0 * SHIFT) * n_r);
	// TT
	float bend = 1.0 / (1.19 / cos_d + 0.36 * cos_d);
	float h = cos_half * (1.0 + bend * (0.6 - 0.8 * cos_phi));
	float f = schlick(0.0465, cos_d * sqrt(clamp(1.0 - h * h, 0.0, 1.0)));
	vec3 through = pow(colour, vec3(0.5 * sqrt(max(1.0 - h * h * bend * bend, 0.0)) / cos_d));
	fibre += backlight * lobe(beta * 0.5 + 0.02, sin_sum - SHIFT) * exp(-3.65 * cos_phi - 3.98) * (1.0 - f) * (1.0 - f) * through;
	// TRT
	f = schlick(0.0465, cos_d * 0.5);
	fibre += lobe(beta * 2.0 + 0.02, sin_sum - 4.0 * SHIFT) * exp(17.0 * cos_phi - 16.78) * (1.0 - f) * (1.0 - f) * f * pow(colour, vec3(0.8 / cos_d));
	fibre *= specular;

	// Hair to hair.
	vec3 facing = normalize(VIEW - t * sin_v);
	float wrapped = clamp((dot(normalize(mix(facing, NORMAL, 0.5)), LIGHT) + 1.0) * 0.25, 0.0, 1.0);
	// Henyey and Greenstein's share for g = 0.5: 6 straight on, 0.2 straight back, 1 on average.
	float ahead = 0.75 * pow(1.25 + vl, -1.5) * clamp((dot(normalize(outward), LIGHT) + 1.0) * 0.25, 0.0, 1.0);
	float grey = max(dot(colour, vec3(0.2126, 0.7152, 0.0722)), 1e-3);
	fibre += scatter * passed_on(colour) * mix(wrapped, ahead, forward) / PI * pow(colour / grey, vec3(1.0 - clamp(ATTENUATION, 0.0, 1.0)));

	// The body hides a light behind it; so close to the skin the shadow map cannot tell. Hair combed far from its root
	// lies over other skin: there the light that reaches it through the hair knows of the head.
	float risen = mix(smoothstep(-0.35, 0.15, dot(normalize(skin), LIGHT)), 1.0, led);
	SPECULAR_LIGHT += max(fibre, vec3(0.0)) * risen * through_hair(open.x + dot(open.yzw, LIGHT), colour) * ATTENUATION * LIGHT_COLOR;
}
