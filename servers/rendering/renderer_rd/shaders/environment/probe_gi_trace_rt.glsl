#[compute]

#version 460

#VERSION_DEFINES

#extension GL_EXT_ray_query : require

// Probe GI trace pass on the hardware ray tracing scene: the same job as probe_gi.glsl's MODE_TRACE, but the rays go
// through the scenario's TLAS and materials come from the surface cache. So probes also see moving objects and
// textures, and geometry outside the volume's box. A shader of its own because ray queries need GLSL 4.60 and must
// not reach drivers without them.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

// Glass and instances with GI mode Disabled.
#define RT_IGNORE_INSTANCE_FLAGS RT_INSTANCE_FLAG_NO_PROBE_RAYS
#define RT_SCENE_SET 0
#define RT_NO_PROBE_VOLUMES
#include "ray_tracing_scene_inc.glsl"

#define PROBE_TRACE_SET 1
#include "probe_gi_trace_inc.glsl"

// Probes often sit exactly on a wall (the box edge of a room); rays start this far out so they do not hit it.
#define RAY_OFFSET 1e-4

bool light_blocked(vec3 origin, vec3 dir, float max_t) {
	if (max_t <= RAY_OFFSET) {
		return false; // The light touches the surface; an empty ray interval is invalid.
	}
	return !rt_visible(origin + dir * RAY_OFFSET, dir, max_t - RAY_OFFSET);
}

// Whether the ray hit the back of a triangle. Front faces are clockwise, as everywhere in Godot. Worked out from the
// winding because rayQueryGetIntersectionFrontFaceEXT reports the opposite side for Godot's meshes. In object
// space the result also holds for mirrored instances.
bool hit_backface(RTInstance p_instance, uint p_primitive, vec3 p_object_dir) {
	uint base = p_instance.index_offset + p_primitive * 3u;
	vec3 p0 = rt_fetch_position(rt_indices.data[base + 0u] + p_instance.vertex_offset);
	vec3 p1 = rt_fetch_position(rt_indices.data[base + 1u] + p_instance.vertex_offset);
	vec3 p2 = rt_fetch_position(rt_indices.data[base + 2u] + p_instance.vertex_offset);
	return dot(cross(p2 - p0, p1 - p0), p_object_dir) > 0.0;
}

void main() {
	vec3 origin;
	vec3 dir;
	if (!probe_ray(origin, dir)) {
		return;
	}
	origin += dir * RAY_OFFSET;

	RTHit hit;
	if (!rt_trace(origin, dir, 1e5, RT_MASK_VISIBLE, hit)) {
		store_miss(dir);
		return;
	}

	RTInstance instance = rt_instances.data[hit.instance];
	bool two_sided = (instance.flags & RT_INSTANCE_FLAG_TWO_SIDED) != 0u;
	// The inverse of the 3x3 part is enough: only the direction matters.
	if (!two_sided && hit_backface(instance, hit.primitive, inverse(mat3(hit.object_to_world)) * dir)) {
		store_backface(hit.t);
		return;
	}

	RTSurface s = rt_surface_from_hit(hit, origin, dir);
	// Real materials reflect at most ~90%; brighter values would make the bounce run away.
	vec3 albedo = min(s.albedo, vec3(0.9));
	// Not rt_shade_surface: its indirect light is the lightmap or the probes with their energy applied. The probes'
	// own bounce source is this volume as it was last frame, and the volume's light list holds every direct light.
	store_hit(s.position, s.normal, s.geometric_normal, dir, hit.t, albedo, s.emission);
}
