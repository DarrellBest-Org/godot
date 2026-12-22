// Parallax occlusion mapping: relief on flat geometry by marching the view ray through a height field.
//
// The height field is yours. Before including this file write a function and name it (this is what a function pointer
// would be if the shader language had one):
//
//     float my_height(vec2 uv, float footprint) { ... }   // 0 = the bottom of the relief, 1 = the mesh's own surface
//     #define POM_HEIGHT(uv, footprint) my_height(uv, footprint)
//     #include "res://addons/aaa_render/shaders/pom.gdshaderinc"
//
// uv is in meters on the surface and footprint is the size of a pixel there in meters: a texture turns it into a mip
// level, log2(footprint * texels / size in meters), a pattern fades what is smaller. Do not use derivatives in it; it is called in a loop.
//
// Relief only goes down from the mesh, so props standing on the mesh stand on the tops. No uniforms, no varyings, no
// built-ins here. pom_surface.gdshaderinc is the ready-made wiring (uniforms, vertex(), light()) for a whole material.

#ifndef POM_HEIGHT
#error Define POM_HEIGHT(uv, footprint) before including pom.gdshaderinc
#endif

struct PomFrame {
	vec3 position;     // world, on the mesh
	vec3 normal;       // the mesh's world normal
	vec3 to_eye;       // world, unit
	vec2 uv;           // meters
	vec3 u_axis;       // world gradient of uv.x: moving by d changes uv.x by dot(d, u_axis)
	vec3 v_axis;
	vec2 uv_dx;        // uv's change to the next pixel, from the smooth mesh: use it with textureGrad after the march
	vec2 uv_dy;
	float footprint;   // meters a pixel
};

struct PomSettings {
	float depth_m;       // from height 1 down to 0
	int min_steps;
	int max_steps;       // the cost knob; 0 = no relief (plain normal mapping)
	float feature_m;     // the march samples about this often along the surface: the narrowest ridge it must not miss
	float fade_start_m;  // distance from the eye where the relief starts to flatten, and where it is flat
	float fade_end_m;
	float graze_flat;    // sine of the angle between the surface and the view ray where the relief is flat ...
	float graze_full;    // ... and from where it is full
};

struct PomHit {
	vec2 uv;           // where the ray meets the relief
	float height;      // 0..1 there
	float depth_m;     // the relief's depth after fading (0 = flat)
	vec3 position;     // world
	float footprint;
};

// The two world directions a surface facing `normal` lays its uv along (its dominant axis, V down on walls), the same
// projection as scan_frame() in surface_common.gdshaderinc.
void pom_box_axes(vec3 normal, out vec3 u_axis, out vec3 v_axis) {
	vec3 a = abs(normal);
	if (a.y >= a.x && a.y >= a.z) {
		u_axis = vec3(1.0, 0.0, 0.0);
		v_axis = vec3(0.0, 0.0, 1.0);
	} else if (a.x >= a.z) {
		u_axis = vec3(0.0, 0.0, 1.0);
		v_axis = vec3(0.0, -1.0, 0.0);
	} else {
		u_axis = vec3(1.0, 0.0, 0.0);
		v_axis = vec3(0.0, -1.0, 0.0);
	}
}

// A frame for any planar world projection. For triplanar blending call it once per axis pair that has weight.
// Derivatives are taken from the position, not the uv, so there is no seam where the dominant axis changes.
PomFrame pom_plane_frame(vec3 position, vec3 normal, vec3 to_eye, vec3 u_axis, vec3 v_axis) {
	PomFrame frame;
	frame.position = position;
	frame.normal = normal;
	frame.to_eye = to_eye;
	frame.u_axis = u_axis;
	frame.v_axis = v_axis;
	frame.uv = vec2(dot(position, u_axis), dot(position, v_axis));
	vec3 dx = dFdx(position);
	vec3 dy = dFdy(position);
	frame.uv_dx = vec2(dot(dx, u_axis), dot(dx, v_axis));
	frame.uv_dy = vec2(dot(dy, u_axis), dot(dy, v_axis));
	// Between the pixel's long and short side: the long side alone blurs the relief away at a glance.
	frame.footprint = sqrt(length(frame.uv_dx) * length(frame.uv_dy));
	return frame;
}

PomFrame pom_box_frame(vec3 position, vec3 normal, vec3 to_eye) {
	vec3 u_axis;
	vec3 v_axis;
	pom_box_axes(normal, u_axis, v_axis);
	return pom_plane_frame(position, normal, to_eye, u_axis, v_axis);
}

// A frame for a mesh's own UVs (uv in meters: UV times the texture's size). Mirrored and stretched UVs work.
PomFrame pom_uv_frame(vec3 position, vec3 normal, vec3 to_eye, vec2 uv) {
	vec3 dx = dFdx(position);
	vec3 dy = dFdy(position);
	vec3 across_x = cross(dy, normal);
	vec3 across_y = cross(normal, dx);
	float area = dot(dx, across_x);
	area = abs(area) < 1e-12 ? 1e-12 : area;
	PomFrame frame;
	frame.position = position;
	frame.normal = normal;
	frame.to_eye = to_eye;
	frame.uv = uv;
	frame.uv_dx = dFdx(uv);
	frame.uv_dy = dFdy(uv);
	frame.u_axis = (frame.uv_dx.x * across_x + frame.uv_dy.x * across_y) / area;
	frame.v_axis = (frame.uv_dx.y * across_x + frame.uv_dy.y * across_y) / area;
	frame.footprint = sqrt(length(frame.uv_dx) * length(frame.uv_dy));
	return frame;
}

// The uv change for a world move within the surface. The surface may lean against the projection plane.
vec2 pom_uv_move(PomFrame frame, vec3 direction) {
	vec3 within = direction - frame.normal * dot(direction, frame.normal);
	return vec2(dot(within, frame.u_axis), dot(within, frame.v_axis));
}

// How much of the relief is left. The mesh is flat, so its outline cannot follow the relief: flatten before the view
// gets that shallow, and with distance.
float pom_fade(PomFrame frame, PomSettings settings, float eye_distance) {
	float facing = dot(frame.normal, frame.to_eye);
	return smoothstep(settings.graze_flat, settings.graze_full, facing)
			* (1.0 - smoothstep(settings.fade_start_m, settings.fade_end_m, eye_distance));
}

PomHit pom_march(PomFrame frame, PomSettings settings, float eye_distance) {
	PomHit hit;
	hit.uv = frame.uv;
	hit.position = frame.position;
	hit.footprint = frame.footprint;
	hit.depth_m = settings.max_steps > 0 ? settings.depth_m * pom_fade(frame, settings, eye_distance) : 0.0;
	if (hit.depth_m < 0.00005) {
		hit.depth_m = 0.0;
		hit.height = clamp(POM_HEIGHT(hit.uv, hit.footprint), 0.0, 1.0);
		return hit;
	}
	// The ray reaches depth d at d / facing along it; `travel` is how far uv moves from the top to the bottom.
	float reach = hit.depth_m / max(dot(frame.normal, frame.to_eye), 0.02);
	vec2 travel = -pom_uv_move(frame, frame.to_eye) * reach;
	// Straight on, the ray hardly moves sideways and few steps do; far away a pixel covers several features.
	int steps = clamp(int(ceil(length(travel) / max(settings.feature_m, hit.footprint))),
			min(settings.min_steps, settings.max_steps), settings.max_steps);
	float above = 0.0;  // the last depth (0..1) known to be above the relief
	float below = 1.0;
	float above_gap = 1.0 - clamp(POM_HEIGHT(frame.uv, hit.footprint), 0.0, 1.0);
	float below_gap = 0.0;
	for (int i = 1; i <= steps; i++) {
		float t = float(i) / float(steps);
		float gap = 1.0 - t - clamp(POM_HEIGHT(frame.uv + travel * t, hit.footprint), 0.0, 1.0);
		if (gap <= 0.0) {
			below = t;
			below_gap = gap;
			break;
		}
		above = t;
		above_gap = gap;
	}
	for (int i = 0; i < 5; i++) {
		float t = 0.5 * (above + below);
		float gap = 1.0 - t - clamp(POM_HEIGHT(frame.uv + travel * t, hit.footprint), 0.0, 1.0);
		if (gap <= 0.0) {
			below = t;
			below_gap = gap;
		} else {
			above = t;
			above_gap = gap;
		}
	}
	float t = mix(above, below, above_gap / max(above_gap - below_gap, 1e-6));
	hit.uv = frame.uv + travel * t;
	hit.height = 1.0 - t;
	hit.position = frame.position - frame.to_eye * (reach * t);
	return hit;
}

// How much of a light gets to the hit past the relief around it, 0..1. `softness` is the tangent of the light's
// angular radius (the real sun: 0.0047; a hazy one 0.02 or more).
float pom_shadow(PomFrame frame, PomHit hit, vec3 to_light, float feature_m, int max_steps, float softness) {
	float rise = dot(frame.normal, to_light);
	if (hit.depth_m <= 0.0 || max_steps <= 0) {
		return 1.0;
	}
	if (rise <= 0.0) {
		return 0.0;
	}
	float climb = (1.0 - hit.height) * hit.depth_m;  // meters up to where nothing can be in the way
	// A little past the top: rays that just clear an edge are in its penumbra.
	climb /= 1.0 - min(softness / rise, 0.5);
	float path = climb / max(rise, 0.02);
	vec2 travel = pom_uv_move(frame, to_light) * path;
	int steps = clamp(int(ceil(length(travel) / max(feature_m, hit.footprint))), min(4, max_steps), max_steps);
	float seen = 1.0;
	for (int i = 1; i <= steps; i++) {
		float t = (float(i) - 0.5) / float(steps);
		float ground = clamp(POM_HEIGHT(hit.uv + travel * t, hit.footprint), 0.0, 1.0);
		// Clearance over distance is about the angle by which the ray misses; 1 % of the depth forgives the march's error.
		float gap = climb * t + (hit.height - ground + 0.01) * hit.depth_m;
		seen = min(seen, smoothstep(-softness, softness, gap / max(path * t, 1e-6)));
		if (seen <= 0.0) {
			break;
		}
	}
	return seen;
}

// World normal of the relief from the height field itself, `depth_m` deep (pass the unfaded depth: where the relief is
// flattened its shading stays). `size` is the distance to difference over, in meters.
vec3 pom_height_normal(PomFrame frame, vec2 uv, float depth_m, float footprint, float size) {
	float du = POM_HEIGHT(uv + vec2(size, 0.0), footprint) - POM_HEIGHT(uv - vec2(size, 0.0), footprint);
	float dv = POM_HEIGHT(uv + vec2(0.0, size), footprint) - POM_HEIGHT(uv - vec2(0.0, size), footprint);
	vec3 slope = (frame.u_axis * du + frame.v_axis * dv) * (depth_m / (2.0 * size));
	slope -= frame.normal * dot(slope, frame.normal);
	return normalize(frame.normal - slope);
}

// World normal from a tangent-space normal map sample (OpenGL convention, 0..1; green is up the picture, against +V).
vec3 pom_map_normal(PomFrame frame, vec3 texel, float strength) {
	vec2 n = (texel.xy * 2.0 - 1.0) * strength;
	float up = sqrt(max(1.0 - dot(n, n), 0.01));
	vec3 lean = frame.u_axis * n.x - frame.v_axis * n.y;
	lean -= frame.normal * dot(lean, frame.normal);
	return normalize(frame.normal * up + lean);
}

// The value to write to DEPTH for a view-space position.
float pom_depth_value(vec3 view_position, mat4 projection) {
	vec4 clip = projection * vec4(view_position, 1.0);
	return clip.z / clip.w;
}

// Godot's default lighting for shaders (Lambert diffuse, GGX specular at SPECULAR 0.5) for a light() that has to exist only to add
// a shadow: writing light() replaces the built-in one.
void pom_default_light(vec3 n, vec3 l, vec3 v, vec3 light, vec3 albedo, float roughness, float metallic,
		float specular_amount, inout vec3 diffuse_light, inout vec3 specular_light) {
	float nl = clamp(dot(n, l), 0.0, 1.0);
	if (nl <= 0.0) {
		return;
	}
	float nv = max(dot(n, v), 1e-4);
	vec3 h = normalize(v + l);
	float nh = clamp(dot(n, h), 0.0, 1.0);
	float lh = clamp(dot(l, h), 0.0, 1.0);
	diffuse_light += light * nl / PI;
	float alpha = max(roughness * roughness, 1e-4);
	float a = nh * alpha;
	float k = alpha / max(1.0 - nh * nh + a * a, 1e-7);
	float spread = k * k / PI;
	float masking = 0.5 / mix(2.0 * nl * nv, nl + nv, alpha);
	vec3 f0 = mix(vec3(0.04), albedo, metallic);
	float f90 = clamp(dot(f0, vec3(16.5)), metallic, 1.0);
	specular_light += light * nl * spread * masking * (f0 + (f90 - f0) * pow(1.0 - lh, 5.0)) * specular_amount;
}
