// Rain water on a floor (AaaWetnessMap, `aaa wetness`): thin puddles in the real low spots, damp soaked margins,
// tide rings, settled silt, a floating dust film and the reflection of the room, all broken by the surface's own relief.
//
// Include it in a spatial shader and, once the dry surface is finished, call in fragment():
//
//     Wet wet = wet_at(world_pos, world_normal, relief);        // relief: meters off the face, grout and chips < 0
//     wet_apply(wet, world_pos, porosity, albedo, roughness);   // porosity: 0 glaze .. 1 bare mortar
//     WetShade shade = wet_shade(wet, world_pos, NORMAL, VIEW, INV_VIEW_MATRIX, PROJECTION_MATRIX, porosity, roughness);
//     NORMAL = shade.normal; EMISSION = shade.emission; ALBEDO = albedo * shade.diffuse; SPECULAR *= shade.specular;
//
// NORMAL passed in is the dry one; under standing water shade.normal is the water's. With no map set everything is
// neutral. The reflection is an AaaPlanarReflection's image when one covers this floor, else the engine's own (probes).

// Set by AaaWetnessMap (layout in wetness_map.gd). R fine clearance, G coarse clearance, B soak, A silt.
uniform sampler2D wetness_map : hint_default_black, filter_linear_mipmap, repeat_disable;
uniform vec3 wetness_origin = vec3(0.0);
uniform vec2 wetness_extent = vec2(1.0);
uniform float wetness_strength = 0.0;

// Per-material dials.
uniform vec3 wet_silt_color : source_color = vec3(0.23, 0.19, 0.135);
uniform float wet_silt : hint_range(0.0, 1.5) = 1.0;
// Dirt the water carried in and dropped: dark crusts with ragged edges, thick enough to stand out of thin puddles.
uniform vec3 wet_mud_color : source_color = vec3(0.24, 0.195, 0.145);
uniform float wet_mud : hint_range(0.0, 1.0) = 0.36;
uniform vec3 wet_dust_color : source_color = vec3(0.47, 0.43, 0.35);
uniform float wet_dust_film : hint_range(0.0, 1.0) = 0.45;
// Absorption of the dirty water, per meter and channel: tannin and silt take blue first.
uniform vec3 wet_absorption = vec3(28.0, 38.0, 62.0);
// Slope of the rings that drips make where rain gets in (0 = still water).
uniform float wet_drips : hint_range(0.0, 0.2) = 0.035;

// Set each frame by an AaaPlanarReflection.
uniform sampler2D reflection_texture : hint_default_black, filter_linear, repeat_disable;
uniform mat4 reflection_view_projection;
uniform float reflection_plane_y = -1000.0;
uniform float reflection_strength = 0.0;
// How far away the reflected scene typically is: sets how much a tilted tile or a ripple moves its image (meters).
uniform float reflection_distance = 7.0;

// Clearance ranges of the map's R and G channels (wetness.py), meters.
const vec2 WET_FINE = vec2(-0.008, 0.008);
const vec2 WET_COARSE = vec2(-0.04, 0.12);
// How far one step of wetness_strength above 1 raises the water (wetness_map.gd), meters.
const float WET_STRENGTH_RISE = 0.004;
// Height over which a porous floor wicks water up from its shoreline (1/e, meters).
const float WET_CAPILLARY = 0.0024;
// How far above the water level a drying skin of water still lies on the floor (meters).
const float WET_SKIN = 0.011;
// Water thinner than this pulls back off the glaze (meters).
const float WET_MIN_SHEET = 0.0005;
// Thickest crust of dropped mud (meters).
const float WET_MUD_HEIGHT = 0.0045;
const float WET_F0 = 0.02;
const float WET_GLAZE_F0 = 0.045;

struct Wet {
	float depth;     // water above this point (meters), negative above the water level
	float sheet;     // 0..1: covered by standing water
	float damp;      // 0..1: soaked or filmed with water
	float silt;      // 0..1: mud left by standing water
	float mud;       // 0..1: covered by a crust of dropped dirt
	float crust;     // height of that crust (meters)
	float film;      // 0..1: dust floating on the water
	float ring;      // 0..1: dried tide line
	float soak;      // 0..1: rain falls here
};

struct WetShade {
	vec3 normal;    // view space
	vec3 emission;
	float diffuse;  // multiplies the albedo (light the reflection took)
	float specular; // multiplies SPECULAR (0 where the mirror supplies the reflection)
};

float wet_hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float wet_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	return mix(mix(wet_hash(i), wet_hash(i + vec2(1.0, 0.0)), u.x),
			mix(wet_hash(i + vec2(0.0, 1.0)), wet_hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

// Four rotated octaves, 0..1 with mean 0.5.
float wet_fbm(vec2 p) {
	const mat2 turn = mat2(vec2(1.6, 1.2), vec2(-1.2, 1.6));
	float sum = 0.0;
	float amp = 0.533;
	for (int i = 0; i < 4; i++) {
		sum += amp * wet_noise(p);
		p = turn * p + 13.7;
		amp *= 0.5;
	}
	return sum;
}

Wet wet_at(vec3 world_pos, vec3 world_normal, float relief) {
	Wet w = Wet(-1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
	// Derivatives are taken before any early exit, where all pixels of a quad still agree.
	float relief_step = fwidth(relief);
	vec2 uv = (world_pos.xz - wetness_origin.xz) / max(wetness_extent, vec2(1e-4));
	bool outside = any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)));
	if (wetness_strength <= 0.0 || world_normal.y < 0.7 || outside || abs(world_pos.y - wetness_origin.y) > 0.05) {
		return w;
	}
	vec4 s = textureLod(wetness_map, uv, 0.0);
	float clearance = (s.r > 0.004 && s.r < 0.996) ? mix(WET_FINE.x, WET_FINE.y, s.r) : mix(WET_COARSE.x, WET_COARSE.y, s.g);
	vec2 p = world_pos.xz;
	// The dirt on the floor makes the waterline ragged at every scale the map cannot hold.
	float ragged = wet_fbm(p * 5.5) - 0.5;
	clearance += ragged * 0.0022 + (wet_noise(p * 61.0) - 0.5) * 0.0005 + (wetness_strength - 1.0) * WET_STRENGTH_RISE;

	// Mud settles round and in the low spots, in drifts tens of centimeters wide whose edges crumble down to grains.
	vec2 drift = p + (vec2(wet_noise(p * 1.9 + 71.0), wet_noise(p * 1.9 + 97.0)) - 0.5) * 0.5;
	float lie = wet_fbm(drift * 1.15 + 61.0) * 0.62 + wet_fbm(p * 8.5 + 23.0) * 0.38;
	lie += 0.16 * s.a + 0.05 * smoothstep(-0.007, 0.002, clearance) - 0.04;
	float crumbs = wet_noise(p * 47.0 + 11.0) * 0.6 + wet_noise(p * 113.0) * 0.4 - 0.5;
	float heap = lie + crumbs * 0.16 - mix(0.78, 0.44, wet_mud);
	w.mud = smoothstep(0.0, 0.025, heap) * step(0.001, wet_mud);
	w.crust = w.mud * WET_MUD_HEIGHT * smoothstep(-0.03, 0.14, heap) * (0.75 + 0.5 * wet_noise(p * 70.0 + 3.0));

	w.soak = s.b;
	w.depth = clearance - max(relief, relief * (1.0 - w.mud)) - w.crust;
	w.sheet = smoothstep(0.0, WET_MIN_SHEET + min(relief_step, 0.002), w.depth);
	float mottle = wet_fbm(p * 1.7 + 31.0);
	float wicked = exp(min(w.depth, 0.0) / WET_CAPILLARY);
	float rained = smoothstep(0.42, 0.62, mottle + 0.55 * (s.b - 0.35)) * step(0.02, s.b);
	// Round the puddles a skin of water too thin to level itself stays behind, patchy as it dries.
	float skin = smoothstep(-WET_SKIN, -0.0005, clearance + (mottle - 0.5) * 0.009 + ragged * 0.003);
	w.damp = clamp(max(wicked, max(rained * 0.75, skin * 0.9)), 0.0, 1.0);
	// Silt lies where water stood, thickest in the deep and in grout, left in blotches.
	float blotch = smoothstep(0.32, 0.7, wet_fbm(p * 4.1 + 7.0) + 0.35 * s.a);
	w.silt = clamp(s.a * (0.35 + 0.9 * blotch) + 0.35 * smoothstep(-0.0008, -0.004, relief) * w.damp, 0.0, 1.0)
			* smoothstep(-0.006, 0.001, clearance) * wet_silt;
	// Each time the puddle shrank it left a line of scum at its edge.
	float line_a = exp(-pow((clearance + 0.0013) / 0.00022, 2.0));
	float line_b = exp(-pow((clearance + 0.0034) / 0.00035, 2.0));
	w.ring = clamp(line_a + 0.6 * line_b, 0.0, 1.0) * smoothstep(0.35, 0.65, wet_fbm(p * 2.3 + 3.0)) * (1.0 - w.sheet);
	// Dust floats in rafts that the last drift of air stretched and curled.
	vec2 curl = vec2(wet_noise(p * 0.9 + 5.0), wet_noise(p * 0.9 + 19.0)) - 0.5;
	float raft = wet_fbm((p + curl * 1.3) * vec2(2.1, 3.4) + 50.0);
	float speck = smoothstep(0.62, 0.8, wet_noise(p * 95.0)) * 0.5 + smoothstep(0.5, 0.75, wet_noise(p * 38.0)) * 0.5;
	w.film = w.sheet * smoothstep(0.5, 0.68, raft) * (0.3 + 0.7 * speck) * wet_dust_film;
	return w;
}

void wet_apply(Wet w, vec3 world_pos, float porosity, inout vec3 albedo, inout float roughness) {
	if (w.damp <= 0.0 && w.ring <= 0.0 && w.mud <= 0.0) {
		return;
	}
	vec2 p = world_pos.xz;
	albedo = mix(albedo, wet_dust_color * 0.9, w.ring * 0.45);
	roughness = mix(roughness, 0.85, w.ring);

	float grain = 0.7 + 0.6 * wet_noise(p * 140.0);
	float mud = clamp(w.silt, 0.0, 0.92);
	albedo = mix(albedo, wet_silt_color * grain, mud);
	albedo = mix(albedo, wet_mud_color * (0.55 + 0.9 * wet_noise(p * 90.0 + 41.0)), w.mud);
	roughness = mix(roughness, 0.92, w.mud);
	mud = max(mud, w.mud);
	float porous = max(porosity, mud);
	roughness = mix(roughness, 0.8, mud * 0.8);

	// Water in the pores replaces air: light is trapped, so the surface goes darker and richer. Glaze has no pores.
	vec3 soaked = pow(max(albedo, vec3(0.0)), vec3(mix(1.0, 1.35, porous))) * mix(0.9, 0.55, porous);
	albedo = mix(albedo, soaked, w.damp);
	roughness = mix(roughness, mix(0.07, 0.5, porous), w.damp * 0.93);

	if (w.sheet > 0.0) {
		// Down through the water and back up.
		vec3 through = exp(-2.0 * max(w.depth, 0.0) * wet_absorption);
		vec3 under = albedo * through + wet_silt_color * 0.35 * (1.0 - through);
		albedo = mix(albedo, mix(under, wet_dust_color * 0.8, w.film), w.sheet);
		roughness = mix(roughness, mix(0.02, 0.5, w.film), w.sheet);
	}
}

// Slope of the rings that falling drops make: one drop at a time in each cell, more often where more rain gets in.
vec2 wet_ring_slope(vec2 p, float soak) {
	vec2 slope = vec2(0.0);
	if (wet_drips <= 0.0 || soak < 0.3) {
		return slope;
	}
	const float cell_m = 0.7;
	vec2 base = floor(p / cell_m);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 cell = base + vec2(float(x), float(y));
			float pick = wet_hash(cell + 3.0);
			float period = mix(9.0, 2.5, soak) * (0.6 + 0.8 * pick);
			float turns = TIME / period + pick * 17.0;
			float beat = floor(turns);
			float age = fract(turns) * period;
			if (age > 1.8) {
				continue;
			}
			vec2 at = (cell + 0.15 + 0.7 * vec2(wet_hash(cell + beat * 1.7), wet_hash(cell - beat * 2.3 + 9.0))) * cell_m;
			vec2 away = p - at;
			float reach = length(away);
			float front = age * 0.24;
			float packet = exp(-pow((reach - front) / 0.028, 2.0)) * exp(-age * 2.2);
			slope += away / max(reach, 1e-3) * sin((reach - front) * 260.0) * packet;
		}
	}
	return slope * wet_drips;
}

vec3 wet_mirror_tap(vec2 uv) {
	// HDR: the sun's disc can overflow a half float. Drop NaN and clamp before it is used.
	vec3 c = textureLod(reflection_texture, clamp(uv, vec2(0.001), vec2(0.999)), 0.0).rgb;
	return any(isnan(c)) ? vec3(0.0) : min(c, vec3(48.0));
}

// The room mirrored in the floor along a reflected ray, blurred by the roughness.
vec3 wet_mirror(vec3 world_pos, vec3 ray, float roughness, out float valid) {
	vec4 clip = reflection_view_projection * vec4(world_pos + ray * reflection_distance, 1.0);
	valid = step(0.05, clip.w);
	vec2 uv = clip.xy / max(clip.w, 0.05) * vec2(0.5, -0.5) + 0.5;
	float radius = roughness * roughness * 1.1;
	vec3 sum = wet_mirror_tap(uv);
	if (radius < 0.0015) {
		return sum;
	}
	for (int i = 1; i < 12; i++) {
		float t = float(i) * 2.399963;
		float r = sqrt(float(i) / 12.0) * radius;
		sum += wet_mirror_tap(uv + vec2(cos(t), sin(t) * 1.8) * r);
	}
	return sum / 12.0;
}

// World normal of the mud's lumps, from the screen-space gradient of their height, eased where grains fall under a pixel.
vec3 wet_crust_normal(vec3 world_pos, float height) {
	vec2 dx = dFdx(world_pos.xz);
	vec2 dy = dFdy(world_pos.xz);
	float det = dx.x * dy.y - dx.y * dy.x;
	vec2 slope = vec2(dFdx(height) * dy.y - dFdy(height) * dx.y, dFdy(height) * dx.x - dFdx(height) * dy.x)
			/ (abs(det) < 1e-12 ? 1e-12 : det);
	return normalize(vec3(-clamp(slope, -1.2, 1.2), 1.0).xzy);
}

WetShade wet_shade(Wet w, vec3 world_pos, vec3 dry_normal, vec3 view, mat4 inv_view, mat4 projection, float porosity, float roughness) {
	WetShade s = WetShade(dry_normal, vec3(0.0), 1.0, 1.0);
	if (w.damp <= 0.0 && w.mud <= 0.0) {
		return s;
	}
	mat3 to_world = mat3(inv_view);
	vec2 slope = wet_ring_slope(world_pos.xz, w.soak);
	vec3 water = normalize(vec3(-slope.x, 1.0, -slope.y));
	vec3 dry = normalize(mix(normalize(to_world * dry_normal), wet_crust_normal(world_pos, w.crust), w.mud));
	vec3 n = normalize(mix(dry, water, w.sheet));
	s.normal = normalize(transpose(to_world) * n);

	// Orthographic views skip the mirror: the engine's ray tracing surface cache captures materials that way, and a
	// screen-space image in EMISSION would be stored as light the floor gives off.
	bool mirrored = projection[3][3] == 0.0 && reflection_strength > 0.0 && abs(world_pos.y - reflection_plane_y) < 0.05;
	// A glazed edge rounding down into the grout looks far off the mirror's plane, where its image says nothing: the
	// probes light those, or single pixels of bright window would crawl along every joint.
	float level = max(w.sheet, w.damp * (1.0 - porosity) * (1.0 - w.mud) * smoothstep(0.96, 0.995, dry.y));
	float weight = mirrored ? level * smoothstep(0.55, 0.3, roughness) : 0.0;
	if (weight > 0.001) {
		vec3 to_eye = normalize(to_world * view);
		vec3 ray = reflect(-to_eye, n);
		ray.y = max(ray.y, 0.01);
		float valid;
		vec3 image = wet_mirror(world_pos, normalize(ray), roughness, valid);
		weight *= valid;
		float f0 = mix(WET_GLAZE_F0, WET_F0, w.sheet);
		float facing = clamp(dot(n, to_eye), 0.0, 1.0);
		float fresnel = f0 + (max(1.0 - roughness, f0) - f0) * pow(1.0 - facing, 5.0);
		s.emission = image * fresnel * weight * reflection_strength;
		s.diffuse = 1.0 - fresnel * weight;
		s.specular = 1.0 - weight;
	}
	return s;
}
