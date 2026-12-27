// The octahedral impostor's shared code: impostor.gdshader (the engine's own light on the frames' normals) and
// impostor_lit.gdshader (defines IMPOSTOR_LIT: its own light, for leafy canopies) include it.
//
// Octahedral impostor (hemisphere): a camera-facing quad that shows a model through pictures of it baked from
// frames x frames directions over the upper hemisphere (`aaa impostor`, impostor_bake.gd). The four frames around
// the view direction are blended, so turning around the model does not pop. Works for shadows too: in the shadow
// pass the "camera" is the light, so the quad faces the light and shows the model as the light sees it.
//
// Directions map to the frame grid by the hemi-octahedral layout (Praun and Hoppe, "Spherical parametrization
// and remeshing", 2003, used for impostors by Ryan Brucks, "Octahedral Impostors", 2018). The layout here must
// match impostor_bake.gd's _direction().
#include "lod_dissolve.gdshaderinc"

uniform sampler2D albedo_atlas : source_color, filter_linear_mipmap, repeat_disable;
// Normals in the model's own space, 0..1 per channel (n * 0.5 + 0.5); alpha: depth toward the frame's camera
// from the bounding sphere's centre, -radius..radius as 0..1.
uniform sampler2D normal_atlas : filter_linear_mipmap, repeat_disable;
uniform int frames = 12;
// The model's bounding sphere in its own space: the frames were shot with this centre and radius.
uniform vec3 center = vec3(0.0);
uniform float radius = 1.0;
// How hard the nearest frame wins over the other three (1: a plain blend). A plain blend fills a leafy crown's gaps with
// the other frames' leaves and smears its grain; higher keeps both, and turns from frame to frame over a shorter arc.
uniform float frame_focus : hint_range(1.0, 8.0) = 1.0;
// How far the cut varies from texel to texel (0: one cut everywhere). A texel half covered by leaves is drawn whole or
// not at all; with one cut a crown's small gaps all close, with a spread the share of texels drawn follows the cover
// (after Wyman and McGuire, "Hashed Alpha Testing", 2017). The pattern is fixed to the frames, so it does not crawl.
uniform float cut_spread : hint_range(0.0, 1.0) = 0.0;
uniform float alpha_scissor : hint_range(0.0, 1.0) = 0.5;
// How much alpha grows per mip level, so thin parts keep their coverage far off (0 turns it off).
uniform float mip_coverage : hint_range(0.0, 1.0) = 0.15;
uniform float roughness : hint_range(0.0, 1.0) = 0.9;
uniform float specular : hint_range(0.0, 1.0) = 0.5;
// Light coming through thin parts (leaves) from behind.
uniform vec3 backlight : source_color = vec3(0.0);
// For plants: how much of the sky the plant hides from a texel (green), and which texels are leaves (red; the baker writes it for a model with cut-out surfaces), and for those the
// leaf shader's own tint and light through the blade (aaa_foliage's leaf.gdshader), to match a mesh drawn with it.
uniform sampler2D leaf_atlas : hint_default_black, filter_linear_mipmap, repeat_disable;
uniform vec4 leaf_tint : source_color = vec4(1.0);
uniform vec3 leaf_transmission_tint : source_color = vec3(0.86, 0.95, 0.30);
uniform float leaf_transmission : hint_range(0.0, 4.0) = 0.0;
// How much of that hidden sky counts. Leave at 0 for a model whose UV2 holds something else.
uniform float crown_shade : hint_range(0.0, 1.0) = 0.0;
// The least a leaf may face the camera, as the cosine (leaf.gdshader's least_facing): shading normals bent past the
// crown's edge would mirror the sky in full.
uniform float least_facing : hint_range(0.0, 0.8) = 0.0;

#ifdef IMPOSTOR_LIT
// Shade the model casts on itself, found in the stored depth (0 turns it off).
uniform float self_shadow : hint_range(0.0, 1.0) = 1.0;
// How far (in radii) the depth must stand in front of a point to shade it: past the leaf's own card and the blur of
// four blended frames. At 0.1 a leafy canopy loses as much light as its mesh does to a real shadow map.
uniform float self_shadow_bias : hint_range(0.0, 0.3) = 0.1;
// For crowns: how fast light dies behind the first leaves, per radius of model it passes (0: a solid, dark just past the
// bias). Light gets into a crown through its gaps, so what reaches a depth falls off by this rate, in flecks.
uniform float self_shadow_density : hint_range(0.0, 20.0) = 0.0;
// How much that light comes as flecks, whole or not at all from texel to texel, and not as an even dimming.
uniform float self_shadow_flecks : hint_range(0.0, 1.0) = 0.0;
// How much of the spread of the averaged normals counts in the light (0: lit as one flat face).
uniform float normal_spread : hint_range(0.0, 1.0) = 1.0;

varying vec3 mean_normal;  // view space; shorter than 1 where the normals it averages differ
varying vec3 hit_local;
varying float fleck;  // 0..1, fixed to the texel
varying flat mat3 view_to_model;
#endif

varying flat ivec2 frame_base;
varying vec2 frame_blend;
varying vec3 local_position;
varying flat vec3 camera_local;
// Orthographic cameras (directional light shadows) look along one axis: the view ray is that axis everywhere,
// not the line from the camera's position (which, for a shadow cascade, sits somewhere near its middle).
varying flat vec3 view_axis;
varying flat float orthographic;

// Hemi-octahedral: a direction with y >= 0 to 0..1 grid coordinates.
vec2 hemi_octa_encode(vec3 d) {
	d.y = max(d.y, 0.0);
	vec3 a = abs(d);
	vec2 p = d.xz / max(a.x + a.y + a.z, 1e-6);
	return vec2(p.x + p.y, p.x - p.y) * 0.5 + 0.5;
}

// Grid coordinates 0..1 to a direction (the inverse of hemi_octa_encode; impostor_bake.gd's _direction()).
vec3 hemi_octa_decode(vec2 uv) {
	vec2 q = uv * 2.0 - 1.0;
	vec2 p = vec2(q.x + q.y, q.x - q.y) * 0.5;
	return normalize(vec3(p.x, 1.0 - abs(p.x) - abs(p.y), p.y));
}

// The quad's axes for a view direction (from the model toward the camera); the same as the baker's camera.
void quad_axes(vec3 d, out vec3 right, out vec3 up) {
	vec3 reference = abs(d.y) > 0.999 ? vec3(0.0, 0.0, -1.0) : vec3(0.0, 1.0, 0.0);
	right = normalize(cross(reference, d));
	up = cross(d, right);
}

varying flat float dissolved;

void vertex() {
	dissolved = dissolve_share(dissolve, MAIN_CAM_INV_VIEW_MATRIX[3].xyz, true);
	// The view direction in the model's own space (rotation and position undone, scale kept out).
	mat4 to_model = inverse(MODEL_MATRIX);
	camera_local = (to_model * vec4(CAMERA_POSITION_WORLD, 1.0)).xyz;
	view_axis = normalize((to_model * vec4(INV_VIEW_MATRIX[2].xyz, 0.0)).xyz);  // toward the camera
	orthographic = PROJECTION_MATRIX[3][3] == 1.0 ? 1.0 : 0.0;
	vec3 to_camera = orthographic > 0.5 ? view_axis : normalize(camera_local - center);
	vec2 grid = hemi_octa_encode(to_camera) * float(frames - 1);
	frame_base = clamp(ivec2(floor(grid)), ivec2(0), ivec2(frames - 2));
	frame_blend = clamp(grid - vec2(frame_base), 0.0, 1.0);
	vec3 right;
	vec3 up;
	quad_axes(to_camera, right, up);
	// QuadMesh of size 2: VERTEX.xy in -1..1.
	VERTEX = center + (right * VERTEX.x + up * VERTEX.y) * radius;
	local_position = VERTEX;
	NORMAL = to_camera;
#ifdef IMPOSTOR_LIT
	view_to_model = mat3(to_model) * mat3(INV_VIEW_MATRIX);
#endif
}

// Where this pixel's view ray crosses the plane frame `frame` was shot on, in that frame's 0..1 picture
// coordinates: each of the four blended frames is read where it shows the same point, not at the quad's UV,
// which would smear the frames over each other (ghosting) when the view is between them.
// `hit` is the point (model space) where the ray meets the stored surface, for lighting and depth.
vec2 frame_uv(ivec2 frame, out vec3 hit, out float settled) {
	vec3 d = hemi_octa_decode(vec2(frame) / float(frames - 1));
	vec3 right;
	vec3 up;
	quad_axes(d, right, up);
	vec3 ray = orthographic > 0.5 ? -view_axis : local_position - camera_local;
	float along = dot(ray, d);
	if (abs(along) < 1e-5) {
		along = -1e-5;
	}
	// First where the ray crosses the frame's centre plane, then (twice) where it reaches the depth stored
	// there: the frame is read where it shows the surface the ray hits, so parallax between frames lines up.
	float height = 0.0;
	vec2 uv = vec2(0.5);
	vec2 before = uv;
	for (int step = 0; step < 3; step++) {
		before = uv;
		float t = (height + dot(center - local_position, d)) / along;
		vec3 offset = local_position + ray * t - center;
		uv = clamp(vec2(dot(offset, right), -dot(offset, up)) / radius * 0.5 + 0.5, vec2(0.001), vec2(0.999));
		height = (texture(normal_atlas, (vec2(frame) + uv) / float(frames)).a * 2.0 - 1.0) * radius;
	}
	hit = local_position + ray * ((height + dot(center - local_position, d)) / along);
	// A ray past the model's edge never settles on a surface: each step reads another leaf's depth. That is not a hit.
	settled = 1.0 - smoothstep(0.02, 0.06, distance(uv, before));
	return uv;
}

vec4 frame_sample(sampler2D atlas, ivec2 frame, vec2 uv) {
	return texture(atlas, (vec2(frame) + uv) / float(frames));
}

void fragment() {
	if (lod_dissolved(dissolved, FRAGCOORD.xy, true)) {
		discard;
	}
	vec3 hit00;
	vec3 hit10;
	vec3 hit01;
	vec3 hit11;
	vec4 settled;
	vec2 uv00 = frame_uv(frame_base, hit00, settled.x);
	vec2 uv10 = frame_uv(frame_base + ivec2(1, 0), hit10, settled.y);
	vec2 uv01 = frame_uv(frame_base + ivec2(0, 1), hit01, settled.z);
	vec2 uv11 = frame_uv(frame_base + ivec2(1, 1), hit11, settled.w);
	vec4 weights = vec4(
		(1.0 - frame_blend.x) * (1.0 - frame_blend.y),
		frame_blend.x * (1.0 - frame_blend.y),
		(1.0 - frame_blend.x) * frame_blend.y,
		frame_blend.x * frame_blend.y);
	if (frame_focus > 1.0) {
		weights = pow(weights, vec4(frame_focus));
		weights /= weights.x + weights.y + weights.z + weights.w;
	}
	// Light, shadows and depth at the surface the frames show, not on the flat quad: otherwise the quad facing the
	// camera and the quad facing the sun (the shadow pass) cross, and the half of the camera's quad behind the
	// sun's is shadowed in straight-edged wedges (seen on the pool's trees from outside, review on PR 15).
	vec3 hit = hit00 * weights.x + hit10 * weights.y + hit01 * weights.z + hit11 * weights.w;
	vec4 view_hit = VIEW_MATRIX * MODEL_MATRIX * vec4(hit, 1.0);
	LIGHT_VERTEX = view_hit.xyz;
	vec4 clip_hit = PROJECTION_MATRIX * view_hit;
	DEPTH = clip_hit.z / clip_hit.w;
	vec4 albedo = frame_sample(albedo_atlas, frame_base, uv00) * weights.x
		+ frame_sample(albedo_atlas, frame_base + ivec2(1, 0), uv10) * weights.y
		+ frame_sample(albedo_atlas, frame_base + ivec2(0, 1), uv01) * weights.z
		+ frame_sample(albedo_atlas, frame_base + ivec2(1, 1), uv11) * weights.w;
	vec3 normal = frame_sample(normal_atlas, frame_base, uv00).rgb * weights.x
		+ frame_sample(normal_atlas, frame_base + ivec2(1, 0), uv10).rgb * weights.y
		+ frame_sample(normal_atlas, frame_base + ivec2(0, 1), uv01).rgb * weights.z
		+ frame_sample(normal_atlas, frame_base + ivec2(1, 1), uv11).rgb * weights.w;
	// The baker bleeds each frame's colour into its clear pixels, so the blend does not darken the edges.
	vec2 plant = frame_sample(leaf_atlas, frame_base, uv00).rg * weights.x
		+ frame_sample(leaf_atlas, frame_base + ivec2(1, 0), uv10).rg * weights.y
		+ frame_sample(leaf_atlas, frame_base + ivec2(0, 1), uv01).rg * weights.z
		+ frame_sample(leaf_atlas, frame_base + ivec2(1, 1), uv11).rg * weights.w;
	float leaf = plant.r;
	AO = 1.0 - plant.g * crown_shade;
	ALBEDO = albedo.rgb * mix(vec3(1.0), leaf_tint.rgb, leaf);
	// Averaged alpha in smaller mips falls under the cut and thin parts vanish with distance; scaling it by the
	// mip level keeps the covered area about the same (Ben Golus, "Anti-aliased alpha test", 2017). The level
	// comes from screen derivatives (textureQueryLod is missing in GLSL ES, the Compatibility renderer).
	vec2 texels = (vec2(frame_base) + uv00) / float(frames) * vec2(textureSize(albedo_atlas, 0));
	float lod = 0.5 * log2(max(max(dot(dFdx(texels), dFdx(texels)), dot(dFdy(texels), dFdy(texels))), 1e-8));
	ALPHA = albedo.a * dot(settled, weights) * (1.0 + max(lod, 0.0) * mip_coverage);
	ALPHA_SCISSOR_THRESHOLD = alpha_scissor;
#ifdef IMPOSTOR_LIT
	fleck = 0.5;
#endif
	if (cut_spread > 0.0) {
		vec2 nearest = weights.x >= max(weights.y, max(weights.z, weights.w)) ? uv00
			: (weights.y >= max(weights.z, weights.w) ? uv10 : (weights.z >= weights.w ? uv01 : uv11));
		float across = float(textureSize(albedo_atlas, 0).x / frames);
		vec2 cell = floor(nearest * across * exp2(-floor(max(lod, 0.0))));
		float hash = fract(52.9829189 * fract(dot(cell, vec2(0.06711056, 0.00583715))));
		ALPHA_SCISSOR_THRESHOLD = clamp(alpha_scissor + (hash - 0.5) * cut_spread, 0.02, 0.98);
#ifdef IMPOSTOR_LIT
		fleck = fract(52.9829189 * fract(dot(cell + vec2(17.0, 43.0), vec2(0.00583715, 0.06711056))));
#endif
	}
	vec3 world_normal = normalize(normal * 2.0 - 1.0);
	NORMAL = normalize((VIEW_MATRIX * MODEL_MATRIX * vec4(world_normal, 0.0)).xyz);
	float away = (least_facing - dot(NORMAL, VIEW)) * leaf;
	if (least_facing > 0.0 && away > 0.0) {
		NORMAL = normalize(NORMAL + VIEW * away);
	}
	ROUGHNESS = roughness;
	SPECULAR = specular;
	float leaf_luma = max(dot(ALBEDO, vec3(0.2126, 0.7152, 0.0722)), 0.0);
	vec3 through = ALBEDO / max(max(ALBEDO.r, ALBEDO.g), 0.02) * leaf_transmission_tint;
	BACKLIGHT = backlight + through * leaf_transmission * sqrt(leaf_luma) * leaf;
#ifdef IMPOSTOR_LIT
	vec3 averaged = normal * 2.0 - 1.0;
	mean_normal = NORMAL * min(length(averaged), 1.0);
	// The sky is seen in all of a pixel's leaves at once: as wide as they face apart (Toksvig). light() has the glints.
	float kept = max(length(mean_normal), 0.2);
	ROUGHNESS = min(pow(pow(roughness, 4.0) + (1.0 - kept) / kept, 0.25), 1.0);
	hit_local = hit;
#endif
}

#ifdef IMPOSTOR_LIT
// How much of the light from `to_light` (model space) reaches a point of the model past the model itself: the four
// frames shot from around the light's direction are its shadow maps, blended by the same weights as the picture.
// The engine's shadow map answers the same question, so light() takes the smaller of the two, not their product; but
// that map ends at the light's shadow distance, and most impostors stand past it.
// `hidden` is how surely the model itself stands in the way, however much light its gaps let through.
float self_visibility(vec3 point, vec3 to_light, out float hidden) {
	vec2 grid = hemi_octa_encode(to_light) * float(frames - 1);
	ivec2 base = clamp(ivec2(floor(grid)), ivec2(0), ivec2(frames - 2));
	vec2 blend = clamp(grid - vec2(base), 0.0, 1.0);
	vec3 offset = (point - center) / radius;
	float lit = 0.0;
	hidden = 0.0;
	for (int i = 0; i < 4; i++) {
		ivec2 corner = ivec2(i & 1, i >> 1);
		vec3 d = hemi_octa_decode(vec2(base + corner) / float(frames - 1));
		vec3 right;
		vec3 up;
		quad_axes(d, right, up);
		vec2 uv = clamp(vec2(dot(offset, right), -dot(offset, up)) * 0.5 + 0.5, vec2(0.001), vec2(0.999));
		float height = textureLod(normal_atlas, (vec2(base + corner) + uv) / float(frames), 0.0).a * 2.0 - 1.0;
		vec2 weight = mix(1.0 - blend, blend, vec2(corner));
		float behind = height - dot(offset, d);  // radii of model between the point and the light
		float blocked = smoothstep(0.5 * self_shadow_bias, 1.5 * self_shadow_bias, behind);
		lit += weight.x * weight.y * (self_shadow_density > 0.0 ? exp(-self_shadow_density * max(behind, 0.0)) : 1.0 - blocked);
		hidden += weight.x * weight.y * smoothstep(0.0, 0.5 * self_shadow_bias, behind);
	}
	return lit;
}

void light() {
	// A pixel of a far canopy averages many leaves that face different ways. Lit as one face along their mean, it is
	// too bright with the light behind the camera and black against it. The mean's length says how far they spread:
	// 1 is one face, max(n.l, 0); half is normals over the whole visible hemisphere, whose light averages (1 + n.l) / 4;
	// 0 is every direction, 1/4. In between, mixed (within 0.03 of the true average of the jacaranda's normals).
	float agreement = mix(1.0, length(mean_normal), normal_spread);
	float facing = dot(NORMAL, LIGHT);
	float n_dot_l = mix(0.25 + 0.5 * min(agreement, 0.5) * facing, max(facing, 0.0), clamp(2.0 * agreement - 1.0, 0.0, 1.0));
	float reaching = ATTENUATION;
	if (LIGHT_IS_DIRECTIONAL && self_shadow > 0.0) {
		vec3 to_light = normalize(view_to_model * LIGHT);
		float hidden;
		float own = self_visibility(hit_local, to_light, hidden);
		if (self_shadow_density > 0.0) {
			// The engine's map has this model's card in it as a solid: where the model is in its own way, its word goes.
			// (So the shaded side keeps its few flecks inside another object's shadow, too.)
			own = mix(own, step(fleck, own), self_shadow_flecks);
			reaching = mix(min(reaching, own), own, hidden);
		} else {
			reaching = min(reaching, own);
		}
		reaching = mix(ATTENUATION, reaching, self_shadow);
	}
	vec3 light = LIGHT_COLOR * reaching;
	DIFFUSE_LIGHT += light / PI * n_dot_l;
	DIFFUSE_LIGHT += light / PI * (1.0 - n_dot_l) * BACKLIGHT;
	// Specular as the engine's (GGX, Schlick) for one face; for spread normals, the glints of whichever leaves happen to
	// face halfway: F / 4pi for facets of every direction seen in proportion to their projected area.
	vec3 half_way = normalize(VIEW + LIGHT);
	float a = roughness * roughness;
	float n_dot_h = clamp(dot(NORMAL, half_way), 0.0, 1.0);
	float n_dot_v = max(dot(NORMAL, VIEW), 1e-4);
	float l_dot_h = clamp(dot(LIGHT, half_way), 1e-4, 1.0);
	float face = max(facing, 0.0);
	float lobe = a / (1.0 - n_dot_h * n_dot_h + n_dot_h * n_dot_h * a * a);
	float glint = lobe * lobe / PI * face * 0.5 / max(mix(2.0 * face * n_dot_v, face + n_dot_v, a), 1e-4);
	float glints = l_dot_h / (4.0 * PI * mix(l_dot_h, 1.0, a));
	float fresnel = 0.08 * specular + 0.62 * pow(1.0 - l_dot_h, 5.0);
	SPECULAR_LIGHT += light * fresnel * mix(glint, glints, clamp(3.0 - 3.0 * agreement, 0.0, 1.0)) * SPECULAR_AMOUNT;
}
#endif
