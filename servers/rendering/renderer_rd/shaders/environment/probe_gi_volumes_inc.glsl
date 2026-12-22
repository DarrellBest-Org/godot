// The probe GI volumes around a view, for shaders that sample the probes at any position.
// Include after defining PROBE_VOLUMES_SET (the descriptor set index). Uses bindings 14 to 20 of that set.
// Matches RendererRD::ProbeVolumeUniforms (probe_gi.h).

#include "probe_gi_inc.glsl"

// The scenario's active probe GI volumes, smallest first. Slots past the count hold black textures.
layout(set = PROBE_VOLUMES_SET, binding = 14, std140) uniform RTProbeVolumes {
	VolumeData data[PROBE_GI_MAX_VOLUMES];
	uint count;
}
rt_probe_volumes;

layout(set = PROBE_VOLUMES_SET, binding = 15) uniform texture2D rt_probe_irradiance[PROBE_GI_MAX_VOLUMES];
layout(set = PROBE_VOLUMES_SET, binding = 16) uniform texture2D rt_probe_depth[PROBE_GI_MAX_VOLUMES];
layout(set = PROBE_VOLUMES_SET, binding = 17) uniform texture2D rt_probe_offsets[PROBE_GI_MAX_VOLUMES];

// The lights of each volume, PROBE_GI_MAX_LIGHTS apart.
layout(set = PROBE_VOLUMES_SET, binding = 18, std430) restrict readonly buffer RTProbeLights {
	ProbeLight data[];
}
rt_probe_lights;

// The sky as the probes see it. Not always the one of the ambient light above.
#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = PROBE_VOLUMES_SET, binding = 19) uniform texture2DArray rt_probe_sky;
#else
layout(set = PROBE_VOLUMES_SET, binding = 19) uniform texture2D rt_probe_sky;
#endif
layout(set = PROBE_VOLUMES_SET, binding = 20) uniform sampler rt_linear_mipmap_clamp;

// The volumes' energy setting scales the light that surfaces inside them receive.
float volume_energy(vec3 p_position) {
	float energy = 0.0;
	float coverage = 0.0;
	for (uint i = 0u; i < rt_probe_volumes.count && coverage < 0.999; i++) {
		float weight = probe_volume_fade(rt_probe_volumes.data[i], p_position) * (1.0 - coverage);
		energy += rt_probe_volumes.data[i].energy * weight;
		coverage += weight;
	}
	return energy + 1.0 - coverage;
}

// Walks over the volumes as probe_gi.glsl's MODE_APPLY does. Returns the light, and in alpha how much of it the volumes cover.
vec4 probe_volumes_blend(vec3 p_position, vec3 p_normal, vec3 p_view_dir, vec3 p_lookup_dir, bool p_radiance, bool p_bounce) {
	vec3 light = vec3(0.0);
	float coverage = 0.0;
	for (uint i = 0u; i < rt_probe_volumes.count && coverage < 0.999; i++) {
		VolumeData v = rt_probe_volumes.data[i];
		float fade = probe_volume_fade(v, p_position);
		if (fade <= 0.0) {
			continue;
		}
		ProbeWeights weights = probe_volume_weights(v, rt_probe_depth[i], rt_probe_offsets[i], rt_linear_mipmap_clamp, p_position, p_normal, p_view_dir);
		vec4 value = p_radiance ? probe_volume_radiance(v, weights, rt_probe_irradiance[i], rt_linear_mipmap_clamp, p_lookup_dir) : probe_volume_irradiance(v, weights, rt_probe_irradiance[i], rt_linear_mipmap_clamp, p_lookup_dir);
		if (value.a <= 0.0) {
			continue;
		}
		float weight = fade * (1.0 - coverage);
		light += value.rgb * (p_bounce ? v.bounce : v.energy) * weight;
		coverage += weight;
	}
	return vec4(light, coverage);
}

// The probes' light on a surface: as it is seen, or, with p_bounce, what it bounces on.
vec4 probe_volumes_light(vec3 p_position, vec3 p_normal, vec3 p_view_dir, bool p_bounce) {
	return probe_volumes_blend(p_position, p_normal, p_view_dir, p_normal, false, p_bounce);
}

// The light that comes to a point in the air from direction p_dir. p_normal is that of the surface it is for: probes behind
// that surface count less.
vec4 probe_volumes_radiance(vec3 p_position, vec3 p_normal, vec3 p_dir) {
	return probe_volumes_blend(p_position, p_normal, vec3(0.0), p_dir, true, false);
}
