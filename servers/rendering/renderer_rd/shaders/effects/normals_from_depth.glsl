#[compute]

#version 450

#VERSION_DEFINES

// Rebuilds the view space normals of what is on screen from its depth, in the form the depth prepass writes them, for screen space effects
// that read nothing else of a surface.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source_depth;
layout(rgba8, set = 0, binding = 1) uniform restrict writeonly image2D dest_normal;

layout(push_constant, std430) uniform Params {
	mat4 inv_projection;
	ivec2 screen_size;
	ivec2 pad;
}
params;

vec3 compute_view_pos(ivec2 p_pixel_pos, float p_depth) {
	vec2 ndc = (vec2(p_pixel_pos) + 0.5) / vec2(params.screen_size) * 2.0 - 1.0;
	vec4 pos = params.inv_projection * vec4(ndc, p_depth, 1.0);
	return pos.xyz / pos.w;
}

float load_depth(ivec2 p_pixel_pos) {
	return texelFetch(source_depth, clamp(p_pixel_pos, ivec2(0), params.screen_size - 1), 0).x;
}

void main() {
	ivec2 pixel_pos = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel_pos, params.screen_size))) {
		return;
	}

	float depth = load_depth(pixel_pos);
	if (depth == 0.0) {
		// Nothing was drawn here.
		imageStore(dest_normal, pixel_pos, vec4(0.0));
		return;
	}

	// On each axis, take the neighbor that lies on the same plane: the one whose own neighbor leads to the depth found here.
	// https://habr.com/ru/articles/744336/
	vec4 h = vec4(load_depth(pixel_pos + ivec2(-1, 0)), load_depth(pixel_pos + ivec2(-2, 0)), load_depth(pixel_pos + ivec2(1, 0)), load_depth(pixel_pos + ivec2(2, 0)));
	vec4 v = vec4(load_depth(pixel_pos + ivec2(0, -1)), load_depth(pixel_pos + ivec2(0, -2)), load_depth(pixel_pos + ivec2(0, 1)), load_depth(pixel_pos + ivec2(0, 2)));
	vec2 h_error = abs((2.0 * h.xz - h.yw) - depth);
	vec2 v_error = abs((2.0 * v.xz - v.yw) - depth);

	// At the borders only one neighbor exists.
	bool h_before = pixel_pos.x == params.screen_size.x - 1 || (pixel_pos.x > 0 && h_error.x < h_error.y);
	bool v_before = pixel_pos.y == params.screen_size.y - 1 || (pixel_pos.y > 0 && v_error.x < v_error.y);

	vec3 center = compute_view_pos(pixel_pos, depth);
	vec3 h_delta = h_before ? center - compute_view_pos(pixel_pos + ivec2(-1, 0), h.x) : compute_view_pos(pixel_pos + ivec2(1, 0), h.z) - center;
	vec3 v_delta = v_before ? center - compute_view_pos(pixel_pos + ivec2(0, -1), v.x) : compute_view_pos(pixel_pos + ivec2(0, 1), v.z) - center;

	vec3 normal = normalize(cross(v_delta, h_delta));

	// Full roughness, not moving.
	imageStore(dest_normal, pixel_pos, vec4(normal * 0.5 + 0.5, 127.0 / 255.0));
}
