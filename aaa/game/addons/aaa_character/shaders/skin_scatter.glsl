#[compute]
#version 450
// Skin scatter: light that enters skin leaves it a few millimetres away. Spreads the diffuse light of skin pixels
// with Burley's normalized diffusion profile ("Approximate Reflectance Profiles for Efficient Subsurface
// Scattering", 2015), one mean free path per colour channel, over real distances in the scene.
//
// Samples a disc around the pixel with the density of the widest channel's profile, so few taps go to waste. Each tap is
// weighed by the profile at its true distance (depth included: a chin does not bleed onto the neck behind it).
// The skin's own albedo is divided out before the spread and multiplied back after, so light blurs and pores, freckles
// and red blotches stay sharp. Alpha (from skin.gdshader) carries its luminance; its hue is how the pixel's
// unspread light differs from that of its surroundings, as lamps change colour far more slowly than skin does. Spread along
// with the light, the hue of anything under 2 mm would be lost, and skin of one even hue looks like wax.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D light;
layout(set = 0, binding = 1) uniform sampler2D depth_texture;
layout(rgba16f, set = 0, binding = 2) uniform restrict writeonly image2D result;

layout(push_constant, std430) uniform Params {
	vec4 projection;  // P[0][0], P[1][1], P[2][2], P[3][2]
	vec2 size;
	float orthogonal;
	float samples;
	vec4 radius[4];  // rgb: profile scale d of each skin profile in metres, a unused
	float frame;
	float pad0;
	float pad1;
	float pad2;
} params;

const float PI = 3.14159265;
const float GOLDEN = 2.39996323;
const float MIN_ALBEDO = 0.02;
const vec3 LUMINANCE = vec3(0.2126, 0.7152, 0.0722);

// Alpha written by skin.gdshader: 4 + profile + albedo luminance. Anything outside [4, 8) is not skin.
bool is_skin(float code) {
	return code >= 4.0 && code < 8.0;
}

// Where two profiles meet, anti-aliasing has averaged their codes to one that means something else.
bool is_blend(ivec2 cell, float code) {
	for (int axis = 0; axis < 2; axis++) {
		ivec2 step_ = ivec2(1 - axis, axis);
		float a = texelFetch(light, max(cell - step_, ivec2(0)), 0).a;
		float b = texelFetch(light, min(cell + step_, ivec2(params.size) - 1), 0).a;
		if (is_skin(a) && is_skin(b) && int(a) != int(b) && min(abs(code - a), abs(code - b)) > 0.1) {
			return true;
		}
	}
	return false;
}

float view_depth(vec2 uv) {
	float depth = textureLod(depth_texture, uv, 0.0).r;  // reversed: 1 near, 0 far, as the projection is
	return params.orthogonal > 0.5 ? (params.projection.w - depth) / params.projection.z
		: params.projection.w / max(depth + params.projection.z, 1e-7);
}

const float REDDEST = 2.0;  // the most red over luminance that scattered light may have

// Distance (in units of d) whose share of the profile's light is u: closed form of the profile's inverse CDF
// (Golubev, "Efficient Screen-Space Subsurface Scattering Using Burley's Normalized Diffusion", 2020).
float profile_distance(float u) {
	u = 1.0 - u;
	float g = 1.0 + 4.0 * u * (2.0 * u + sqrt(1.0 + 4.0 * u * u));
	float n = pow(g, -1.0 / 3.0);
	float p = g * n * n;
	return 3.0 * log((1.0 + p + n) / (4.0 * u));
}

// Burley's profile without its constant: exp(-r/d) + exp(-r/3d) over d * r.
vec3 profile(float r, vec3 d) {
	return (exp(-r / d) + exp(-r / (3.0 * d))) / (d * r);
}

float interleaved_noise(vec2 p) {
	return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	vec4 centre = texelFetch(light, cell, 0);
	if (!is_skin(centre.a) || is_blend(cell, centre.a)) {
		imageStore(result, cell, is_skin(centre.a) ? vec4(centre.rgb, 0.0) : centre);
		return;
	}
	int kind = int(centre.a) - 4;
	float albedo = max(fract(centre.a), MIN_ALBEDO);
	vec3 d = max(params.radius[kind].rgb, vec3(1e-6));
	float widest = max(d.r, max(d.g, d.b));

	vec2 uv = (vec2(cell) + 0.5) / params.size;
	float z = view_depth(uv);
	// Pixels per metre at this depth.
	vec2 scale = 0.5 * params.size * params.projection.xy / (params.orthogonal > 0.5 ? 1.0 : max(z, 1e-4));

	int count = int(params.samples);
	float turn = 2.0 * PI * interleaved_noise(vec2(cell) + 5.588238 * params.frame);
	vec3 sum = vec3(0.0);
	vec3 paint = vec3(0.0);  // the same light, all channels spread alike
	vec3 total = vec3(0.0);
	for (int i = 0; i < count; i++) {
		float r = max(widest * profile_distance((float(i) + 0.5) / float(count)), 1e-6);
		float angle = turn + GOLDEN * float(i);
		vec2 offset = r * vec2(cos(angle), sin(angle)) * scale;
		ivec2 at = ivec2(floor(vec2(cell) + 0.5 + offset));
		if (any(lessThan(at, ivec2(0))) || any(greaterThanEqual(at, ivec2(params.size)))) {
			continue;
		}
		vec4 tap = texelFetch(light, at, 0);
		if (!is_skin(tap.a) || int(tap.a) - 4 != kind) {
			continue;  // other flesh has another colour: an eye would turn as red as the lid beside it
		}
		float dz = view_depth((vec2(at) + 0.5) / params.size) - z;
		float flat_density = profile(r, vec3(widest)).x;
		vec3 weight = profile(sqrt(r * r + dz * dz), d) / flat_density;
		float share = 1.0 / max(fract(tap.a), MIN_ALBEDO);
		sum += weight * tap.rgb * share;
		paint += weight.g * tap.rgb * share;
		total += weight;
	}
	vec3 spread = centre.rgb;
	if (all(greaterThan(total, vec3(1e-6)))) {
		// Where next to no light falls the pixel has no hue of its own: there it keeps its surroundings'.
		float here = dot(centre.rgb, LUMINANCE);
		vec3 around = sum / total * albedo;
		vec3 hue = centre.rgb / max(here, 1e-6) * dot(paint, LUMINANCE) / max(paint, vec3(1e-6));
		vec3 own = around * clamp(hue, 0.25, 4.0);
		spread = mix(around, own, smoothstep(0.02, 0.2, here / max(dot(around, LUMINANCE), 1e-6)));
	}
	// Red goes deepest, so all that reaches the line between two lips is red, and it would glow like an ember.
	float grey = dot(spread, LUMINANCE);
	float reddest = spread.r / max(grey, 1e-6);
	spread = mix(vec3(grey), spread, min(1.0, (REDDEST - 1.0) / max(reddest - 1.0, 1e-6)));
	// Alpha 0: done, so Godot's own subsurface pass (if on for other materials) leaves this pixel alone.
	imageStore(result, cell, vec4(spread, 0.0));
}
