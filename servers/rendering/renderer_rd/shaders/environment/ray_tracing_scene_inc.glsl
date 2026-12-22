// Ray tracing scene: the TLAS of one scenario plus the geometry heaps every BLAS was built from.
// Include after `#extension GL_EXT_ray_query : require` and after defining RT_SCENE_SET (the descriptor set index).
// Define RT_NO_PROBE_VOLUMES to leave out the probe GI volumes (for the pass that relights them).
// Matches RendererRD::RayTracingScene (ray_tracing_scene.h).
//
// Trace with rt_trace (closest hit) or rt_visible (shadow rays) instead of a rayQuery of your own: materials with
// holes are non-opaque, and a loop that does not confirm their candidates never hits them.

#include "../oct_inc.glsl"

#include "probe_gi_inc.glsl"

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
#define RT_INSTANCE_FLAG_ALPHA_MASK 2u // Bits 16-31 of the flags are the layer in rt_alpha_masks.
#define RT_INSTANCE_FLAG_NO_PROBE_RAYS 4u

// Rays of a shader that defines this pass through instances with any of these flags.
#ifndef RT_IGNORE_INSTANCE_FLAGS
#define RT_IGNORE_INSTANCE_FLAGS 0u
#endif

// TLAS instance mask bit of shadow casters (RayTracingScene::MASK_SHADOW_CASTER). Bits 0-6 are visual layers.
#define RT_MASK_SHADOW_CASTER 0x80u
#define RT_MASK_VISIBLE 0x7Fu // Every visual layer.

#define RT_INVALID 0xFFFFFFFFu
#define RT_NO_LIGHTMAP 0xFFu
#define RT_LIGHTMAP_CAPTURE 0xFEu

struct RTInstance {
	uint vertex_offset;
	uint index_offset;
	uint flags;
	uint rest_vertex_offset; // The mesh as it was made. Differs from vertex_offset if a skeleton or blend shapes deform it.
	uvec2 albedo; // half4: linear rgb, alpha. Used when the mesh has no card set yet.
	uvec2 emission; // half4: linear rgb * energy, unused.
	uint card_set; // RTCardSet index or RT_INVALID.
	uint lightmap; // Bits 0-7: RTFrame lightmap slot (RT_NO_LIGHTMAP if none), bits 16-31: slice.
	uvec2 lightmap_uv_scale; // half4: offset xy, scale zw (as the scene shader's lightmap_uv_scale).
};

// One record per drawn surface, indexed by rayQueryGet*InstanceCustomIndexEXT (the items of a multimesh share theirs).
layout(set = RT_SCENE_SET, binding = 4, std430) restrict readonly buffer RTInstances {
	RTInstance data[];
}
rt_instances;

// Surface cache (RayTracingSurfaceCache): six orthographic captures of each mesh's material output.
struct RTCardSet {
	vec3 aabb_min;
	float margin;
	vec3 aabb_size;
	uint ready;
	uvec2 rects[6]; // x | y << 16, width | height << 16 (atlas texels).
};

layout(set = RT_SCENE_SET, binding = 5, std430) restrict readonly buffer RTCardSets {
	RTCardSet data[];
}
rt_card_sets;

layout(set = RT_SCENE_SET, binding = 6) uniform sampler2D rt_card_albedo; // Linear filtering.
layout(set = RT_SCENE_SET, binding = 7) uniform sampler2D rt_card_emission; // Linear filtering.
layout(set = RT_SCENE_SET, binding = 8) uniform sampler2D rt_card_depth; // Nearest filtering.

#define RT_MAX_LIGHTMAPS 8

layout(set = RT_SCENE_SET, binding = 9) uniform texture2DArray rt_lightmap_textures[RT_MAX_LIGHTMAPS];
layout(set = RT_SCENE_SET, binding = 10) uniform sampler rt_linear_clamp;

struct RTLightmap {
	vec4 to_lightmap[3]; // Rows of the world to lightmap basis (for SH lightmaps).
	vec4 params; // x: exposure normalization, y: 1.0 if spherical harmonics.
};

// Frame lighting shared by every ray traced pass.
layout(set = RT_SCENE_SET, binding = 11, std140) uniform RTFrame {
	vec4 sun_direction; // xyz: towards the sun, w: 1.0 if there is a sun.
	vec4 sun_color; // rgb * energy, w: 1.0 if the sun is baked into lightmaps (static bake mode).
	vec4 ambient_color; // Environment ambient (rgb * energy), used by hits without baked light or probes. w: share from the sky.
	vec4 to_sky[3]; // Rows of the world to sky basis; w: sky energy, radiance border size, the sun's indirect energy.
	RTLightmap lightmaps[RT_MAX_LIGHTMAPS];
}
rt_frame;

// Materials with holes, drawn over UV 0 to 1: albedo and alpha (RayTracingSurfaceCache). Linear filtering, repeats.
layout(set = RT_SCENE_SET, binding = 12) uniform sampler2DArray rt_alpha_masks;

// The sky's radiance octmap; its roughest level is the ambient light.
#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = RT_SCENE_SET, binding = 13) uniform sampler2DArray rt_sky_radiance;
#else
layout(set = RT_SCENE_SET, binding = 13) uniform sampler2D rt_sky_radiance;
#endif

// The closest hit of rt_trace.
struct RTHit {
	float t;
	uint instance; // Index in rt_instances.
	uint tlas_instance; // Unique per TLAS instance (each item of a multimesh).
	uint primitive;
	vec2 barycentrics;
	mat4x3 object_to_world;
};

#ifndef RT_NO_PROBE_VOLUMES
// The scenario's active probe GI volumes, smallest first. Slots past the count hold black textures.
layout(set = RT_SCENE_SET, binding = 14, std140) uniform RTProbeVolumes {
	VolumeData data[PROBE_GI_MAX_VOLUMES];
	uint count;
}
rt_probe_volumes;

layout(set = RT_SCENE_SET, binding = 15) uniform texture2D rt_probe_irradiance[PROBE_GI_MAX_VOLUMES];
layout(set = RT_SCENE_SET, binding = 16) uniform texture2D rt_probe_depth[PROBE_GI_MAX_VOLUMES];
layout(set = RT_SCENE_SET, binding = 17) uniform texture2D rt_probe_offsets[PROBE_GI_MAX_VOLUMES];

// The lights of each volume, PROBE_GI_MAX_LIGHTS apart.
layout(set = RT_SCENE_SET, binding = 18, std430) restrict readonly buffer RTProbeLights {
	ProbeLight data[];
}
rt_probe_lights;

// The sky as the probes see it. Not always the one of the ambient light above.
#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = RT_SCENE_SET, binding = 19) uniform texture2DArray rt_probe_sky;
#else
layout(set = RT_SCENE_SET, binding = 19) uniform texture2D rt_probe_sky;
#endif
layout(set = RT_SCENE_SET, binding = 20) uniform sampler rt_linear_mipmap_clamp;
#endif

struct RTSurface {
	vec3 position;
	vec3 normal; // World space, facing the ray.
	vec3 geometric_normal; // World space, facing the ray.
	vec3 view_dir; // World space, back along the ray.
	vec2 uv;
	vec2 uv2;
	vec3 rest_position; // On the undeformed mesh, in its own space, as the cards show it.
	vec3 rest_normal; // Interpolated vertex normal in the same space (not flipped).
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

vec4 rt_unpack_half4(uvec2 p_packed) {
	return vec4(unpackHalf2x16(p_packed.x), unpackHalf2x16(p_packed.y));
}

vec4 rt_alpha_mask_sample(RTInstance p_instance, vec2 p_uv) {
	return textureLod(rt_alpha_masks, vec3(p_uv, float(p_instance.flags >> 16u)), 0.0);
}

// Whether a non-opaque candidate triangle covers the ray, or the ray goes through a hole. The material pass writes
// alpha 0 or 1 for scissor and hash; blended materials (glass) stop a ray from half coverage up.
bool rt_candidate_covered(uint p_instance, uint p_primitive, vec2 p_barycentrics) {
	RTInstance inst = rt_instances.data[p_instance];
	if ((inst.flags & RT_IGNORE_INSTANCE_FLAGS) != 0u) {
		return false;
	}
	if ((inst.flags & RT_INSTANCE_FLAG_ALPHA_MASK) == 0u) {
		return true;
	}
	uint base = inst.index_offset + p_primitive * 3u;
	vec2 uv0 = uintBitsToFloat(rt_attributes.data[rt_indices.data[base + 0u] + inst.vertex_offset].zw);
	vec2 uv1 = uintBitsToFloat(rt_attributes.data[rt_indices.data[base + 1u] + inst.vertex_offset].zw);
	vec2 uv2 = uintBitsToFloat(rt_attributes.data[rt_indices.data[base + 2u] + inst.vertex_offset].zw);
	vec2 uv = uv0 * (1.0 - p_barycentrics.x - p_barycentrics.y) + uv1 * p_barycentrics.x + uv2 * p_barycentrics.y;
	return rt_alpha_mask_sample(inst, uv).a >= 0.5;
}

// Samples one card of a card set at an object space point. False when the card saw something else there
// (its depth disagrees, unless p_any_depth) or nothing at all.
bool rt_card_sample(RTCardSet p_set, uint p_card, vec3 p_object_position, bool p_any_depth, out vec3 r_albedo, out vec3 r_emission) {
	uint a = p_card / 2u;
	bool positive = (p_card & 1u) == 0u;
	uint ua = (a + 1u) % 3u;
	uint va = (a + 2u) % 3u;

	vec3 rel = p_object_position - p_set.aabb_min;
	float un = clamp(rel[ua] / p_set.aabb_size[ua], 0.0, 1.0);
	float vn = clamp(rel[va] / p_set.aabb_size[va], 0.0, 1.0);
	if (!positive) {
		un = 1.0 - un;
	}

	uvec2 packed_rect = p_set.rects[p_card];
	vec2 origin = vec2(float(packed_rect.x & 0xFFFFu), float(packed_rect.x >> 16u));
	vec2 size = vec2(float(packed_rect.y & 0xFFFFu), float(packed_rect.y >> 16u));
	vec2 texel = origin + vec2(un, vn) * size; // The material pass does not flip Y, so v goes up with the image rows.

	ivec2 nearest = ivec2(clamp(floor(texel), origin, origin + size - 1.0));
	float depth = texelFetch(rt_card_depth, nearest, 0).r;
	float expected = (positive ? (p_set.aabb_size[a] - rel[a]) : rel[a]) + p_set.margin;
	// A card texel spans this much of the box; slanted surfaces move that much in depth across it.
	float texel_size = max(p_set.aabb_size[ua] / size.x, p_set.aabb_size[va] / size.y);
	if (!p_any_depth && abs(depth - expected) > texel_size * 2.0 + p_set.aabb_size[a] * 0.01) {
		return false;
	}

	vec2 atlas_size = vec2(textureSize(rt_card_albedo, 0));
	vec2 filtered = clamp(texel, origin + 0.5, origin + size - 0.5) / atlas_size;
	vec4 albedo = textureLod(rt_card_albedo, filtered, 0.0);
	if (albedo.a < 0.05) {
		return false;
	}
	// Coverage-weighted: empty texels next to an edge have zero alpha and would darken the filtered colour.
	r_albedo = albedo.rgb / albedo.a;
	r_emission = textureLod(rt_card_emission, filtered, 0.0).rgb / albedo.a;
	return true;
}

// Fills albedo and emission from the instance's card set, trying the cards that face the surface the most first.
// Falls back to the alpha mask (leaves inside a tree, which no card sees), then to the material's constants.
void rt_surface_material(inout RTSurface s, RTInstance p_instance) {
	vec4 constant_albedo = rt_unpack_half4(p_instance.albedo);
	s.albedo = constant_albedo.rgb;
	s.emission = rt_unpack_half4(p_instance.emission).rgb;
	if ((p_instance.flags & RT_INSTANCE_FLAG_ALPHA_MASK) != 0u) {
		vec4 masked = rt_alpha_mask_sample(p_instance, s.uv);
		if (masked.a >= 0.5) {
			s.albedo = masked.rgb;
		}
	}
	if (p_instance.card_set == RT_INVALID) {
		return;
	}
	RTCardSet set = rt_card_sets.data[p_instance.card_set];
	if (set.ready == 0u) {
		return;
	}

	vec3 n = s.rest_normal;
	vec3 an = abs(n);
	// Axes ordered by how much the surface faces them.
	uvec3 order = an.x >= an.y ? (an.y >= an.z ? uvec3(0u, 1u, 2u) : (an.x >= an.z ? uvec3(0u, 2u, 1u) : uvec3(2u, 0u, 1u)))
							   : (an.x >= an.z ? uvec3(1u, 0u, 2u) : (an.y >= an.z ? uvec3(1u, 2u, 0u) : uvec3(2u, 1u, 0u)));
	// Surfaces no card sees (the inside of a fold, a rail behind another) take the colour of what covers them:
	// the material's constants are white for anything textured.
	for (uint i = 0u; i < 6u; i++) {
		uint axis = order[i % 3u];
		if (an[axis] < 0.05 && i % 3u > 0u) {
			continue; // Seen edge-on from this side: the card holds nothing useful.
		}
		uint card = axis * 2u + (n[axis] >= 0.0 ? 0u : 1u);
		vec3 albedo;
		vec3 emission;
		if (rt_card_sample(set, card, s.rest_position, i >= 3u, albedo, emission)) {
			s.albedo = albedo;
			s.emission = emission;
			return;
		}
	}
}

// Finds the closest surface along a ray among the instances of a cull mask. False if there is none.
bool rt_trace(vec3 p_origin, vec3 p_dir, float p_max_t, uint p_cull_mask, out RTHit r_hit) {
	rayQueryEXT rq;
	rayQueryInitializeEXT(rq, rt_tlas, gl_RayFlagsNoneEXT, p_cull_mask, p_origin, 0.0, p_dir, p_max_t);
	// Only non-opaque triangles come back as candidates; opaque ones are committed during traversal.
	while (rayQueryProceedEXT(rq)) {
		if (rayQueryGetIntersectionTypeEXT(rq, false) == gl_RayQueryCandidateIntersectionTriangleEXT &&
				rt_candidate_covered(uint(rayQueryGetIntersectionInstanceCustomIndexEXT(rq, false)), uint(rayQueryGetIntersectionPrimitiveIndexEXT(rq, false)), rayQueryGetIntersectionBarycentricsEXT(rq, false))) {
			rayQueryConfirmIntersectionEXT(rq);
		}
	}
	if (rayQueryGetIntersectionTypeEXT(rq, true) != gl_RayQueryCommittedIntersectionTriangleEXT) {
		return false;
	}
	r_hit.t = rayQueryGetIntersectionTEXT(rq, true);
	r_hit.instance = uint(rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true));
	r_hit.tlas_instance = uint(rayQueryGetIntersectionInstanceIdEXT(rq, true));
	r_hit.primitive = uint(rayQueryGetIntersectionPrimitiveIndexEXT(rq, true));
	r_hit.barycentrics = rayQueryGetIntersectionBarycentricsEXT(rq, true);
	r_hit.object_to_world = rayQueryGetIntersectionObjectToWorldEXT(rq, true);
	return true;
}

// Whether a ray in world space direction p_dir hit the back of a one-sided surface. Front faces are clockwise, as
// everywhere in Godot. Worked out from the winding because rayQueryGetIntersectionFrontFaceEXT reports the opposite side
// for Godot's meshes. In object space the result also holds for mirrored instances.
bool rt_hit_backface(RTHit p_hit, vec3 p_dir) {
	RTInstance inst = rt_instances.data[p_hit.instance];
	if ((inst.flags & RT_INSTANCE_FLAG_TWO_SIDED) != 0u) {
		return false;
	}
	uint base = inst.index_offset + p_hit.primitive * 3u;
	vec3 p0 = rt_fetch_position(rt_indices.data[base + 0u] + inst.vertex_offset);
	vec3 p1 = rt_fetch_position(rt_indices.data[base + 1u] + inst.vertex_offset);
	vec3 p2 = rt_fetch_position(rt_indices.data[base + 2u] + inst.vertex_offset);
	return dot(cross(p2 - p0, p1 - p0), inverse(mat3(p_hit.object_to_world)) * p_dir) > 0.0;
}

// The normal inside a triangle from its packed vertex normals, or the geometric one where those cancel out.
vec3 rt_interpolate_normal(uint p_n0, uint p_n1, uint p_n2, vec3 p_bary, vec3 p_geometric) {
	vec3 n = rt_oct_to_normal(p_n0) * p_bary.x + rt_oct_to_normal(p_n1) * p_bary.y + rt_oct_to_normal(p_n2) * p_bary.z;
	return dot(n, n) > 1e-12 ? normalize(n) : normalize(p_geometric);
}

// Rebuilds the surface at a hit of rt_trace.
RTSurface rt_surface_from_hit(RTHit p_hit, vec3 p_ray_origin, vec3 p_ray_dir) {
	RTInstance inst = rt_instances.data[p_hit.instance];

	uint base = inst.index_offset + p_hit.primitive * 3u;
	uint i0 = rt_indices.data[base + 0u] + inst.vertex_offset;
	uint i1 = rt_indices.data[base + 1u] + inst.vertex_offset;
	uint i2 = rt_indices.data[base + 2u] + inst.vertex_offset;

	vec3 bary = vec3(1.0 - p_hit.barycentrics.x - p_hit.barycentrics.y, p_hit.barycentrics.x, p_hit.barycentrics.y);

	uvec4 a0 = rt_attributes.data[i0];
	uvec4 a1 = rt_attributes.data[i1];
	uvec4 a2 = rt_attributes.data[i2];

	mat3 normal_matrix = transpose(inverse(mat3(p_hit.object_to_world)));

	vec3 p0 = rt_fetch_position(i0);
	vec3 p1 = rt_fetch_position(i1);
	vec3 p2 = rt_fetch_position(i2);
	vec3 object_geometric = cross(p1 - p0, p2 - p0);
	vec3 geometric = normalize(normal_matrix * object_geometric);

	vec3 object_n = rt_interpolate_normal(a0.x, a1.x, a2.x, bary, object_geometric);
	vec3 n = normalize(normal_matrix * object_n);

	// Face the ray: the winding of the triangle says nothing reliable about the outside (two-sided and open meshes,
	// mirrored instances), so the geometric normal is turned towards the ray and the shading normal follows it.
	if (dot(geometric, p_ray_dir) > 0.0) {
		geometric = -geometric;
	}
	if (dot(n, geometric) < 0.0) {
		n = -n;
	}

	RTSurface s;
	s.position = p_ray_origin + p_ray_dir * p_hit.t;
	s.normal = n;
	s.geometric_normal = geometric;
	s.view_dir = -p_ray_dir;
	s.uv = uintBitsToFloat(a0.zw) * bary.x + uintBitsToFloat(a1.zw) * bary.y + uintBitsToFloat(a2.zw) * bary.z;
	s.uv2 = unpackHalf2x16(a0.y) * bary.x + unpackHalf2x16(a1.y) * bary.y + unpackHalf2x16(a2.y) * bary.z;
	if (inst.rest_vertex_offset == inst.vertex_offset) {
		s.rest_position = p0 * bary.x + p1 * bary.y + p2 * bary.z;
		s.rest_normal = object_n;
	} else {
		uvec3 rest = uvec3(i0, i1, i2) - inst.vertex_offset + inst.rest_vertex_offset;
		vec3 r0 = rt_fetch_position(rest.x);
		vec3 r1 = rt_fetch_position(rest.y);
		vec3 r2 = rt_fetch_position(rest.z);
		s.rest_position = r0 * bary.x + r1 * bary.y + r2 * bary.z;
		s.rest_normal = rt_interpolate_normal(rt_attributes.data[rest.x].x, rt_attributes.data[rest.y].x, rt_attributes.data[rest.z].x, bary, cross(r1 - r0, r2 - r0));
	}
	rt_surface_material(s, inst);
	return s;
}

// Traces a ray against everything that casts shadows. Returns the distance to a blocker, or -1.0 if there is none. The
// blocker is the nearest one, unless p_ray_flags has gl_RayFlagsTerminateOnFirstHitEXT.
float rt_shadow_ray(vec3 p_origin, vec3 p_dir, float p_max_t, uint p_ray_flags) {
	rayQueryEXT rq;
	rayQueryInitializeEXT(rq, rt_tlas, p_ray_flags, RT_MASK_SHADOW_CASTER, p_origin, 0.0, p_dir, p_max_t);
	while (rayQueryProceedEXT(rq)) {
		if (rayQueryGetIntersectionTypeEXT(rq, false) == gl_RayQueryCandidateIntersectionTriangleEXT &&
				rt_candidate_covered(uint(rayQueryGetIntersectionInstanceCustomIndexEXT(rq, false)), uint(rayQueryGetIntersectionPrimitiveIndexEXT(rq, false)), rayQueryGetIntersectionBarycentricsEXT(rq, false))) {
			rayQueryConfirmIntersectionEXT(rq);
		}
	}
	return rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionNoneEXT ? -1.0 : rayQueryGetIntersectionTEXT(rq, true);
}

// True if nothing that casts shadows lies between p_origin and p_origin + p_dir * p_max_t.
bool rt_visible(vec3 p_origin, vec3 p_dir, float p_max_t) {
	return rt_shadow_ray(p_origin, p_dir, p_max_t, gl_RayFlagsTerminateOnFirstHitEXT) < 0.0;
}

// The environment's light from a world space direction, as the scene shader mixes it for ambient light. p_lod is the
// roughness level of the sky.
vec3 rt_environment_light(vec3 p_normal, float p_lod) {
	vec3 ambient = rt_frame.ambient_color.rgb;
	if (rt_frame.ambient_color.w > 0.0) {
		vec3 dir = vec3(dot(rt_frame.to_sky[0].xyz, p_normal), dot(rt_frame.to_sky[1].xyz, p_normal), dot(rt_frame.to_sky[2].xyz, p_normal));
		float border = rt_frame.to_sky[1].w;
		vec2 uv = vec3_to_oct_with_border(normalize(dir), vec2(border, 1.0 - border * 2.0));
#ifdef USE_RADIANCE_OCTMAP_ARRAY
		vec3 sky = textureLod(rt_sky_radiance, vec3(uv, p_lod), 0.0).rgb;
#else
		vec3 sky = textureLod(rt_sky_radiance, uv, p_lod).rgb;
#endif
		ambient = mix(ambient, sky * rt_frame.to_sky[0].w, rt_frame.ambient_color.w);
	}
	return ambient;
}

// The environment's ambient light for a world space normal.
vec3 rt_environment_ambient(vec3 p_normal) {
	return rt_environment_light(p_normal, RT_MAX_ROUGHNESS_LOD);
}

// Ambient light of a surface without a lightmap, as the scene shader ends up with it: the probe GI volumes blended
// over the environment's ambient light (the same walk over the volumes as probe_gi.glsl's MODE_APPLY). With p_bounce, the volumes' share is what the probes
// bounce on, before the energy setting that scales what is seen.
vec3 rt_surface_ambient(RTSurface s, bool p_bounce) {
	vec3 light = vec3(0.0);
	float coverage = 0.0;
#ifndef RT_NO_PROBE_VOLUMES
	for (uint i = 0u; i < rt_probe_volumes.count && coverage < 0.999; i++) {
		VolumeData v = rt_probe_volumes.data[i];
		float fade = probe_volume_fade(v, s.position);
		if (fade <= 0.0) {
			continue;
		}
		vec4 irradiance = probe_volume_sample(v, rt_probe_irradiance[i], rt_probe_depth[i], rt_probe_offsets[i], rt_linear_clamp, s.position, s.normal, s.view_dir, s.normal);
		if (irradiance.a <= 0.0) {
			continue;
		}
		float weight = fade * (1.0 - coverage);
		light += irradiance.rgb * (p_bounce ? v.bounce : v.energy) * weight;
		coverage += weight;
	}
#endif
	return coverage < 0.999 ? light + rt_environment_ambient(s.normal) * (1.0 - coverage) : light;
}

// Irradiance arriving at the surface from everything but real-time lights: the instance's lightmap (as the scene
// shader reads it) or its lightmap probes, else the probe GI volumes around it, else the environment's ambient light.
// p_bounce: see rt_surface_ambient.
vec3 rt_surface_indirect(RTSurface s, RTInstance p_instance, bool p_bounce, out bool r_lightmapped) {
	uint slot = p_instance.lightmap & 0xFFu;
	r_lightmapped = slot < uint(RT_MAX_LIGHTMAPS);
	if (slot == RT_LIGHTMAP_CAPTURE) {
		// Light probes baked with the lightmap, folded into irradiance and a direction when the record was written.
		vec3 direction = vec3(bitfieldExtract(int(p_instance.lightmap), 8, 8), bitfieldExtract(int(p_instance.lightmap), 16, 8), bitfieldExtract(int(p_instance.lightmap), 24, 8)) * (2.0 / 127.0);
		return rt_unpack_half4(p_instance.lightmap_uv_scale).rgb * max(1.0 + dot(direction, s.normal), 0.0);
	}
	if (!r_lightmapped) {
		return rt_surface_ambient(s, p_bounce);
	}

	// Rays next to each other hit objects of different lightmaps. The clamp is for the invocations that are not lightmapped:
	// some drivers read the descriptor for them too.
	slot = min(slot, uint(RT_MAX_LIGHTMAPS - 1));
	RTLightmap lm = rt_frame.lightmaps[slot];
	vec4 uv_scale = rt_unpack_half4(p_instance.lightmap_uv_scale);
	vec3 uvw = vec3(s.uv2 * uv_scale.zw + uv_scale.xy, float(p_instance.lightmap >> 16u));
	float exposure = lm.params.x;

	if (lm.params.y > 0.5) {
		uvw.z *= 4.0; // SH lightmaps use four layers per slice.
		vec3 l0 = textureLod(sampler2DArray(rt_lightmap_textures[nonuniformEXT(slot)], rt_linear_clamp), uvw, 0.0).rgb;
		vec3 l1n1 = (textureLod(sampler2DArray(rt_lightmap_textures[nonuniformEXT(slot)], rt_linear_clamp), uvw + vec3(0.0, 0.0, 1.0), 0.0).rgb - vec3(0.5)) * 2.0;
		vec3 l1_0 = (textureLod(sampler2DArray(rt_lightmap_textures[nonuniformEXT(slot)], rt_linear_clamp), uvw + vec3(0.0, 0.0, 2.0), 0.0).rgb - vec3(0.5)) * 2.0;
		vec3 l1p1 = (textureLod(sampler2DArray(rt_lightmap_textures[nonuniformEXT(slot)], rt_linear_clamp), uvw + vec3(0.0, 0.0, 3.0), 0.0).rgb - vec3(0.5)) * 2.0;
		vec3 n = normalize(vec3(dot(lm.to_lightmap[0].xyz, s.normal), dot(lm.to_lightmap[1].xyz, s.normal), dot(lm.to_lightmap[2].xyz, s.normal)));
		vec3 irradiance = l0 * exposure;
		irradiance += l1n1 * n.y * (l0 * exposure * 4.0);
		irradiance += l1_0 * n.z * (l0 * exposure * 4.0);
		irradiance += l1p1 * n.x * (l0 * exposure * 4.0);
		return max(irradiance, vec3(0.0));
	}
	return textureLod(sampler2DArray(rt_lightmap_textures[nonuniformEXT(slot)], rt_linear_clamp), uvw, 0.0).rgb * exposure;
}

// The sun's light on a surface, with a ray traced shadow.
vec3 rt_surface_sun(RTSurface s) {
	float n_dot_l = dot(s.normal, rt_frame.sun_direction.xyz);
	if (rt_frame.sun_direction.w > 0.0 && n_dot_l > 0.0 && rt_visible(s.position + s.geometric_normal * 0.01, rt_frame.sun_direction.xyz, 1e5)) {
		return rt_frame.sun_color.rgb * n_dot_l;
	}
	return vec3(0.0);
}

// Outgoing diffuse radiance of a hit: the sun (with a ray traced shadow, unless the lightmap already holds it),
// the indirect light and the emission. Units match the scene shader's.
vec3 rt_shade_surface(RTSurface s, uint p_instance) {
	RTInstance inst = rt_instances.data[p_instance];
	bool lightmapped;
	vec3 light = rt_surface_indirect(s, inst, false, lightmapped);

	bool sun_baked = lightmapped && rt_frame.sun_color.w > 0.5;
	if (!sun_baked) {
		light += rt_surface_sun(s);
	}
	return s.albedo * light + s.emission;
}
