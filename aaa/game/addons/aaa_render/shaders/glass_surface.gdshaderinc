// Glass and water as an optical surface: what a pane does to the picture behind it, worked out from its index of
// refraction, thickness and colour instead of a hand-set opacity. Used by glass_surface.gdshader (panes),
// glass_surface_plain.gdshader (the same without screen reads) and water_refractive.gdshader (one interface).
//
// The ray: bent into the glass (Snell), carried through the thickness, bent out again. A flat pane therefore only
// shifts the picture sideways; a pane whose front is not parallel to its back (waves, a normal map) also turns it.
// The leaving ray meets the scene by the depth texture, and that point is what the pixel shows.
//
// Blending (GLASS_BLEND): Godot copies the screen once, before any transparent surface, so a pane that simply drew
// the copy would erase every other pane behind it. Instead a pane draws the CHANGE it makes to that copy:
//
//     frame = keep * frame + (through * copy(refracted) - keep * copy(here)) + its own reflection and dirt
//
// With nothing transparent behind it, frame == copy(here), the two "keep" terms cancel exactly and the pane shows
// through * copy(refracted). With another pane behind, that pane stays, dimmed by this one, and the copy already
// refracted once is never refracted again. The added term can be negative: it needs a float colour buffer
// (Forward+), blend_premul_alpha, and PREMUL_ALPHA_FACTOR = 1.
//
// Define before including:
//   GLASS_NO_SCREEN         no screen or depth texture at all: plain sorted alpha
//   GLASS_SINGLE_INTERFACE  the ray stays in the medium until it meets the scene (water)

#ifndef GLASS_NO_SCREEN
uniform sampler2D glass_screen : hint_screen_texture, repeat_disable, filter_linear_mipmap;
uniform sampler2D glass_depth : hint_depth_texture, repeat_disable, filter_nearest;
#endif

group_uniforms optics;
/// Window glass 1.52, water 1.33, acrylic 1.49. 1.0 neither bends nor reflects.
uniform float ior : hint_range(1.0, 2.5) = 1.52;
/// What white light becomes after absorption_distance metres of the material (Beer-Lambert).
uniform vec3 absorption_color : source_color = vec3(0.80, 0.93, 0.88);
uniform float absorption_distance : hint_range(0.0001, 20.0, 0.0001) = 0.05;
/// 1 leaves transparent surfaces behind this one in view (see "Blending" above). Two thick panes one behind the other
/// then show the picture's hard edges twice, since each only knows the opaque scene; 0 shows a clean single
/// refraction of the opaque scene and nothing transparent behind it.
uniform float show_behind : hint_range(0.0, 1.0) = 1.0;
/// Colour fringes, as in glTF's KHR_materials_dispersion: 20 / the Abbe number (window glass 0.34, flint 0.6). 0 is off.
uniform float dispersion : hint_range(0.0, 5.0) = 0.0;
group_uniforms;

const float GLASS_FAR = 10000.0;
const int GLASS_TAPS = 8;
/// The most of the frame's height the blur's standard deviation may cover.
const float GLASS_MAX_BLUR = 0.12;

struct GlassRay {
	vec3 exit;      // where the ray leaves the pane (view space)
	vec3 direction; // which way
	float path;     // metres travelled inside
};

float glass_luminance(vec3 c) {
	return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

// The way this pixel looks, in view space. Godot's VIEW points at the camera even when an orthographic camera looks
// along parallel lines.
vec3 glass_look(vec3 view_pos, mat4 projection) {
	return projection[3][3] == 1.0 ? vec3(0.0, 0.0, -1.0) : normalize(view_pos);
}

// Unpolarised reflectance of one air-to-glass interface.
float glass_fresnel(float cos_i, float n) {
	cos_i = clamp(cos_i, 0.0, 1.0);
	float cos_t = sqrt(max(1.0 - (1.0 - cos_i * cos_i) / (n * n), 0.0));
	float s = (cos_i - n * cos_t) / max(cos_i + n * cos_t, 1e-6);
	float p = (n * cos_i - cos_t) / max(n * cos_i + cos_t, 1e-6);
	return 0.5 * (s * s + p * p);
}

// Beer-Lambert: the share of each channel left after `path` metres.
vec3 glass_absorb(float path) {
	return pow(max(absorption_color, vec3(1e-4)), vec3(path / absorption_distance));
}

// Both faces and every bounce between them: x = reflected, y = transmitted, for one channel's inner transmittance.
vec2 glass_slab(float fresnel, float inner) {
	float pass_through = (1.0 - fresnel) * (1.0 - fresnel) * inner / max(1.0 - fresnel * fresnel * inner * inner, 1e-4);
	return vec2(fresnel * (1.0 + inner * pass_through), pass_through);
}

// The SPECULAR that makes Godot's Schlick term reflect exactly `reflectance` at this angle.
float glass_specular(float reflectance, float cos_i) {
	float graze = pow(1.0 - clamp(cos_i, 0.0, 1.0), 5.0);
	return sqrt(clamp((reflectance - graze) / max(1.0 - graze, 1e-3), 0.0, 1.0) / 0.16);
}

// Through the material. `front` and `back` are the two faces' normals, both towards the viewer.
GlassRay glass_trace(vec3 view_pos, vec3 incident, vec3 front, vec3 back, float n, float thickness) {
	GlassRay ray;
	vec3 inside = refract(incident, front, 1.0 / n);
	if (dot(inside, inside) < 0.5) {
		inside = incident;
	}
#ifdef GLASS_SINGLE_INTERFACE
	ray.exit = view_pos;
	ray.direction = inside;
	ray.path = 0.0;
#else
	ray.path = thickness / max(dot(inside, -back), 0.1);
	ray.exit = view_pos + inside * ray.path;
	vec3 leaving = refract(inside, back, n);
	// Totally reflected inside: no light comes from there. Keep the inner direction, the least visible lie.
	ray.direction = dot(leaving, leaving) < 0.5 ? inside : leaving;
#endif
	return ray;
}

#ifndef GLASS_NO_SCREEN
float glass_scene_z(vec2 uv, mat4 inv_projection) {
	vec4 p = inv_projection * vec4(uv * 2.0 - 1.0, textureLod(glass_depth, uv, 0.0).r, 1.0);
	return p.z / p.w;
}

// Where the leaving ray meets the scene: xy = screen position, z = metres from the pane, w = clip w there.
// The depth buffer knows only what the camera sees, so this walks to it: guess the distance, look at the depth
// there, guess again. A ray that lands on something in front of the pane goes back to the unbent pixel.
vec4 glass_hit(GlassRay ray, vec2 screen_uv, mat4 projection, mat4 inv_projection) {
	float slope = min(ray.direction.z, -1e-3);
	float straight = clamp((glass_scene_z(screen_uv, inv_projection) - ray.exit.z) / slope, 0.0, GLASS_FAR);
	float along = straight;
	vec4 clip = vec4(0.0);
	vec2 uv = screen_uv;
	for (int i = 0; i < 3; i++) {
		clip = projection * vec4(ray.exit + ray.direction * along, 1.0);
		uv = clamp(clip.xy / clip.w * 0.5 + 0.5, vec2(0.0), vec2(1.0));
		float next = (glass_scene_z(uv, inv_projection) - ray.exit.z) / slope;
		if (next < 0.0) {
			return vec4(screen_uv, straight, clip.w);
		}
		if (i < 2) {
			along = min(next, GLASS_FAR);
		}
	}
	return vec4(uv, along, clip.w);
}

// The screen copy blurred by a Gaussian of `sigma` pixels. Godot's mips are 2 x 2 averages, so level k read with a
// linear filter spreads by 0.5 * 2^k pixels, in blocks: a mip carries half of the variance and 8 Gaussian-spread taps
// the other half, which hides them.
vec3 glass_blur(vec2 uv, float sigma, vec2 pixel) {
	if (sigma < 0.3) {
		return textureLod(glass_screen, uv, 0.0).rgb;
	}
	float lod = max(log2(2.0 * 0.707 * sigma), 0.0);
	vec3 sum = vec3(0.0);
	for (int i = 0; i < GLASS_TAPS; i++) {
		// Half of the variance is -log(u) for the radius squared; 8 midpoints carry 1/1.044 of it.
		float radius = sigma * sqrt(-1.044 * log(1.0 - (float(i) + 0.5) / float(GLASS_TAPS)));
		float angle = 2.39996 * float(i);
		sum += textureLod(glass_screen, uv + vec2(cos(angle), sin(angle)) * radius * pixel, lod).rgb;
	}
	return sum / float(GLASS_TAPS);
}

// Blur on screen, in pixels, of a face with GGX roughness: a facet tilted by a turns the ray by (n - 1) a, and a
// GGX facet slope of alpha is the median, as 1.177 standard deviations is a 2D Gaussian's.
float glass_sigma(vec4 hit, float n, float roughness, float focal_pixels) {
	float turn = (n - 1.0) * roughness * roughness / 1.177;
	return turn * hit.z * focal_pixels / max(hit.w, 1e-3);
}

// What the pane shows of the scene, before the pane's own absorption. `metres` is the ray's way from the surface to
// what it shows (the path through water).
vec3 glass_behind(vec3 view_pos, vec3 incident, vec3 front, vec3 back, float thickness, float roughness, vec2 screen_uv,
		vec2 viewport_size, mat4 projection, mat4 inv_projection, out float metres) {
	vec2 pixel = 1.0 / viewport_size;
	float focal_pixels = 0.5 * abs(projection[1][1]) * viewport_size.y;
	float widest = GLASS_MAX_BLUR * viewport_size.y;
	GlassRay ray = glass_trace(view_pos, incident, front, back, ior, thickness);
	vec4 hit = glass_hit(ray, screen_uv, projection, inv_projection);
	metres = hit.z;
	float sigma = min(glass_sigma(hit, ior, roughness, focal_pixels), widest);
	vec3 seen = glass_blur(hit.xy, sigma, pixel);
	if (dispersion > 0.0) {
		float spread = (ior - 1.0) * 0.025 * dispersion;
		ray = glass_trace(view_pos, incident, front, back, max(ior - spread, 1.0), thickness);
		seen.r = glass_blur(glass_hit(ray, screen_uv, projection, inv_projection).xy, sigma, pixel).r;
		ray = glass_trace(view_pos, incident, front, back, ior + spread, thickness);
		seen.b = glass_blur(glass_hit(ray, screen_uv, projection, inv_projection).xy, sigma, pixel).b;
	}
	return seen;
}
#endif

// The one opacity that stands for a coloured transmittance when blending over what is already in the frame. It is
// the luminance, held down for the deepest colours, where a pane behind would otherwise be subtracted far below black.
float glass_keep(vec3 through) {
	return clamp(min(glass_luminance(through), 4.0 * min(through.r, min(through.g, through.b))), 0.0, 1.0) * show_behind;
}
