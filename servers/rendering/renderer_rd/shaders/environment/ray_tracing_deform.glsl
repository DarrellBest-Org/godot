#[compute]

#version 450

#VERSION_DEFINES

// Copies the vertices that skinning and blend shapes wrote for a mesh instance into its range of the ray tracing heaps,
// where its BLAS is built from them and hits read them. The UVs come from the undeformed mesh.

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(set = 0, binding = 0, std430) restrict writeonly buffer Positions {
	float data[];
}
positions;

layout(set = 0, binding = 1, std430) restrict buffer Attributes {
	uvec4 data[]; // See RTAttributes in ray_tracing_scene_inc.glsl.
}
attributes;

// As skeleton.glsl writes it: every position (float3), then every normal and tangent (unorm16 x2 each, if any).
layout(set = 1, binding = 0, std430) restrict readonly buffer DeformedVertices {
	uint data[];
}
deformed;

layout(push_constant, std430) uniform Params {
	uint vertex_count;
	uint vertex_offset;
	uint rest_vertex_offset;
	uint normal_stride; // In uints, 0 without normals.
}
params;

void main() {
	uint index = gl_GlobalInvocationID.x;
	if (index >= params.vertex_count) {
		return;
	}
	uint vertex = params.vertex_offset + index;

	for (uint i = 0; i < 3; i++) {
		positions.data[vertex * 3 + i] = uintBitsToFloat(deformed.data[index * 3 + i]);
	}

	uvec4 shading = attributes.data[params.rest_vertex_offset + index];
	if (params.normal_stride > 0) {
		uint normal = deformed.data[params.vertex_count * 3 + index * params.normal_stride];
		shading.x = packSnorm2x16(unpackUnorm2x16(normal) * 2.0 - 1.0);
	}
	attributes.data[vertex] = shading;
}
