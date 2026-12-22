// Ray tracing scene: the TLAS of one scenario plus the geometry heaps every BLAS was built from.
// Include after `#extension GL_EXT_ray_query : require` and after defining RT_SCENE_SET (the descriptor set index).
// Matches RendererRD::RayTracingScene (ray_tracing_scene.h).

layout(set = RT_SCENE_SET, binding = 0) uniform accelerationStructureEXT rt_tlas;

// Positions, tightly packed float3 (the BLAS build input).
layout(set = RT_SCENE_SET, binding = 1, std430) restrict readonly buffer RTPositions {
	float data[];
}
rt_positions;

// Triangle indices, local to each geometry's first vertex.
layout(set = RT_SCENE_SET, binding = 2, std430) restrict readonly buffer RTIndices {
	uint data[];
}
rt_indices;

// Per vertex: x = octahedral normal (snorm16 x2), y = reserved, zw = uv (float bits).
layout(set = RT_SCENE_SET, binding = 3, std430) restrict readonly buffer RTAttributes {
	uvec4 data[];
}
rt_attributes;

#define RT_INSTANCE_FLAG_TWO_SIDED 1u

// TLAS instance mask bit of shadow casters (RayTracingScene::MASK_SHADOW_CASTER). Bits 0-6 are visual layers.
#define RT_MASK_SHADOW_CASTER 0x80u

struct RTInstance {
	uint vertex_offset;
	uint index_offset;
	uint flags;
	uint layer_mask;
	uvec2 albedo; // half4: linear rgb, alpha.
	uvec2 emission; // half4: linear rgb * energy, unused.
};

// One record per TLAS instance, indexed by rayQueryGet*InstanceIdEXT.
layout(set = RT_SCENE_SET, binding = 4, std430) restrict readonly buffer RTInstances {
	RTInstance data[];
}
rt_instances;

struct RTSurface {
	vec3 position;
	vec3 normal; // World space, facing the ray.
	vec3 geometric_normal; // World space, facing the ray.
	vec2 uv;
	vec3 albedo;
	vec3 emission;
};

vec3 rt_oct_to_normal(uint p_packed) {
	vec2 e = unpackSnorm2x16(p_packed);
	vec3 v = vec3(e.xy, 1.0 - abs(e.x) - abs(e.y));
	float t = max(-v.z, 0.0);
	v.xy += t * -sign(v.xy);
	return normalize(v);
}

vec3 rt_fetch_position(uint p_vertex) {
	return vec3(rt_positions.data[p_vertex * 3u + 0u], rt_positions.data[p_vertex * 3u + 1u], rt_positions.data[p_vertex * 3u + 2u]);
}

// Rebuilds the surface at a committed triangle hit from the values the ray query reports.
RTSurface rt_surface_from_hit(uint p_instance, uint p_primitive, vec2 p_barycentrics, mat4x3 p_object_to_world, vec3 p_ray_origin, vec3 p_ray_dir, float p_t) {
	RTInstance inst = rt_instances.data[p_instance];

	uint base = inst.index_offset + p_primitive * 3u;
	uint i0 = rt_indices.data[base + 0u] + inst.vertex_offset;
	uint i1 = rt_indices.data[base + 1u] + inst.vertex_offset;
	uint i2 = rt_indices.data[base + 2u] + inst.vertex_offset;

	vec3 bary = vec3(1.0 - p_barycentrics.x - p_barycentrics.y, p_barycentrics.x, p_barycentrics.y);

	uvec4 a0 = rt_attributes.data[i0];
	uvec4 a1 = rt_attributes.data[i1];
	uvec4 a2 = rt_attributes.data[i2];

	mat3 normal_matrix = transpose(inverse(mat3(p_object_to_world)));

	vec3 p0 = rt_fetch_position(i0);
	vec3 p1 = rt_fetch_position(i1);
	vec3 p2 = rt_fetch_position(i2);
	vec3 geometric = normalize(normal_matrix * cross(p1 - p0, p2 - p0));

	vec3 n = rt_oct_to_normal(a0.x) * bary.x + rt_oct_to_normal(a1.x) * bary.y + rt_oct_to_normal(a2.x) * bary.z;
	n = normal_matrix * n;
	n = dot(n, n) > 1e-12 ? normalize(n) : geometric;

	// Face the ray: the winding of the triangle says nothing reliable about the outside (two-sided and open meshes,
	// mirrored instances), so the geometric normal is turned towards the ray and the shading normal follows it.
	if (dot(geometric, p_ray_dir) > 0.0) {
		geometric = -geometric;
	}
	if (dot(n, geometric) < 0.0) {
		n = -n;
	}

	RTSurface s;
	s.position = p_ray_origin + p_ray_dir * p_t;
	s.normal = n;
	s.geometric_normal = geometric;
	s.uv = uintBitsToFloat(a0.zw) * bary.x + uintBitsToFloat(a1.zw) * bary.y + uintBitsToFloat(a2.zw) * bary.z;
	s.albedo = vec3(unpackHalf2x16(inst.albedo.x), unpackHalf2x16(inst.albedo.y).x);
	s.emission = vec3(unpackHalf2x16(inst.emission.x), unpackHalf2x16(inst.emission.y).x);
	return s;
}
