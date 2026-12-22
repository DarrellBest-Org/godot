// What the screen space passes that start rays at visible surfaces share: positions and normals from the prepass, and how
// to tell whether two pixels lie on the same surface.
// Include after declaring `source_depth` and `source_normal_roughness` (sampler2D, nearest), and a uniform block `params`
// with inv_projection, size, orthogonal, pixel_size and lod_threshold (see ray_tracing_sun_shadows.glsl).

#define M_TAU 6.28318530718
#define MAX_HALF_FLOAT 65000.0

// Interleaved gradient noise, as the shadow map filters use it.
float gradient_noise(vec2 p_pos) {
	return fract(52.9829189 * fract(dot(p_pos, vec2(0.06711056, 0.00583715))));
}

vec3 compute_view_pos(ivec2 p_pixel, float p_depth) {
	vec4 pos = params.inv_projection * vec4((vec2(p_pixel) + 0.5) / vec2(params.size) * 2.0 - 1.0, p_depth, 1.0);
	return pos.xyz / pos.w;
}

vec3 fetch_view_pos(ivec2 p_pixel) {
	return compute_view_pos(p_pixel, texelFetch(source_depth, p_pixel, 0).x);
}

vec3 fetch_normal(ivec2 p_pixel) {
	return normalize(texelFetch(source_normal_roughness, p_pixel, 0).xyz * 2.0 - 1.0);
}

float pixel_size_at(vec3 p_view_pos) {
	return params.orthogonal ? params.pixel_size : params.pixel_size * -p_view_pos.z;
}

// The normal of the surface itself, from the depth buffer. The normal buffer holds normal mapped and smoothed normals,
// which say nothing about where the surface around the pixel lies.
vec3 compute_geometric_normal(ivec2 p_pixel, float p_depth, vec3 p_view_pos, vec3 p_shading_normal) {
	// Raw depth is linear in screen space along a plane. So on each axis, the side whose two pixels extrapolate best to the
	// pixel's own depth is on the same surface. The nearer side in depth would often be the wrong one along creases.
	vec3 axis[2];
	for (int i = 0; i < 2; i++) {
		ivec2 ofs = ivec2(1 - i, i);
		float prev = p_pixel[i] > 1 ? abs(2.0 * texelFetch(source_depth, p_pixel - ofs, 0).x - texelFetch(source_depth, p_pixel - ofs * 2, 0).x - p_depth) : 2.0;
		float next = p_pixel[i] < params.size[i] - 2 ? abs(2.0 * texelFetch(source_depth, p_pixel + ofs, 0).x - texelFetch(source_depth, p_pixel + ofs * 2, 0).x - p_depth) : 2.0;
		axis[i] = prev < next ? p_view_pos - fetch_view_pos(p_pixel - ofs) : fetch_view_pos(p_pixel + ofs) - p_view_pos;
	}
	vec3 normal = cross(axis[0], axis[1]);
	float len = length(normal);
	if (len < 1e-12) {
		return p_shading_normal;
	}
	normal /= len;
	if (dot(normal, params.orthogonal ? vec3(0.0, 0.0, 1.0) : -p_view_pos) < 0.0) {
		normal = -normal;
	}
	// Something thinner than a pixel has no neighbor on its own surface.
	return dot(normal, p_shading_normal) > 0.2 ? normal : p_shading_normal;
}

// How much a neighbor belongs to the same surface: 1.0 on the plane through p_view_pos, 0.0 well above or below it.
float surface_weight(vec3 p_view_pos, vec3 p_normal, vec3 p_neighbor_pos, float p_pixel_size) {
	vec3 ofs = p_neighbor_pos - p_view_pos;
	return 1.0 - smoothstep(0.1, 0.3, abs(dot(ofs, p_normal)) / (length(ofs) + p_pixel_size));
}

// How far a ray must start from its surface. The rasterized mesh LOD may lie as deep below the full detail mesh in the ray
// tracing scene as the LOD threshold allows, and float positions get coarser away from the world's origin.
float ray_origin_bias(vec3 p_view_pos, vec3 p_world_pos) {
	vec3 abs_pos = abs(p_world_pos);
	return 0.002 + pixel_size_at(p_view_pos) * max(params.lod_threshold, 0.25) + 5e-7 * max(abs_pos.x, max(abs_pos.y, abs_pos.z));
}
