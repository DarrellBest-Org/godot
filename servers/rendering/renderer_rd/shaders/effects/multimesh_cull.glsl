#[compute]

#version 450

#VERSION_DEFINES

// Keeps the instances of a MultiMesh whose box reaches into the camera's frustum, in their order. The instances are
// handled in chunks of 64, the chunks in blocks of 128. The passes, each after the one before:
// MODE_CULL: tests each instance and leaves one bit for it.
// MODE_BLOCK: sums the chunks of each block.
// MODE_TOTAL: sums the blocks, and writes the number of instances into the draw commands.
// MODE_COPY: copies the instances that stay to where the sums say.

#define CHUNK_SIZE 64
#define BLOCK_SIZE 128

#ifdef MODE_TOTAL
layout(local_size_x = 1, local_size_y = 1, local_size_z = 1) in;
#else
layout(local_size_x = CHUNK_SIZE, local_size_y = 1, local_size_z = 1) in;
#endif

layout(set = 0, binding = 0, std140) uniform Params {
	vec4 planes[6]; // In the space of the instances. Not normalized; what is in front of one is outside.
	vec3 box_center;
	uint instance_count;
	vec3 box_extents;
	uint stride; // Floats of an instance.
	uint current_offset; // In instances, as the next two.
	uint previous_offset;
	uint previous_target; // Where the previous transforms go, or 0 if they are the current ones.
	uint command_count;
}
params;

layout(set = 0, binding = 1, std430) restrict readonly buffer Instances {
	float data[];
}
instances;

layout(set = 0, binding = 2, std430) restrict writeonly buffer Culled {
	float data[];
}
culled;

struct Chunk {
	uint mask[2];
	uint count;
	uint first; // Within its block.
};

layout(set = 0, binding = 3, std430) restrict buffer Chunks {
	Chunk data[];
}
chunks;

layout(set = 0, binding = 4, std430) restrict buffer Blocks {
	uint data[]; // The number of instances after MODE_BLOCK, the first one after MODE_TOTAL.
}
blocks;

layout(set = 0, binding = 5, std430) restrict writeonly buffer Commands {
	uint data[];
}
commands;

#define COMMAND_STRIDE 5

uint get_chunk_count() {
	return (params.instance_count + CHUNK_SIZE - 1) / CHUNK_SIZE;
}

#ifdef MODE_CULL

shared uint shared_mask[2];

bool is_visible(uint p_instance) {
	uint base = (params.current_offset + p_instance) * params.stride;
	vec4 rows[3];
	for (uint i = 0; i < 3; i++) {
		rows[i] = vec4(instances.data[base + i * 4], instances.data[base + i * 4 + 1], instances.data[base + i * 4 + 2], instances.data[base + i * 4 + 3]);
	}

	vec4 center = vec4(params.box_center, 1.0);
	vec4 center_size = vec4(abs(params.box_center), 1.0);
	vec3 position = vec3(dot(rows[0], center), dot(rows[1], center), dot(rows[2], center));
	vec3 position_size = vec3(dot(abs(rows[0]), center_size), dot(abs(rows[1]), center_size), dot(abs(rows[2]), center_size));

	for (uint i = 0; i < 6; i++) {
		vec4 plane = params.planes[i];
		vec3 normal = plane.xyz;
		vec3 axes = abs(normal.x * rows[0].xyz + normal.y * rows[1].xyz + normal.z * rows[2].xyz);
		float reach = dot(axes, params.box_extents);
		// More than the rounding of the numbers above can be, so that nothing in view is lost to it.
		float slack = 2e-6 * (dot(abs(normal), position_size) + abs(plane.w) + reach);
		if (dot(normal, position) - plane.w > reach + slack) {
			return false;
		}
	}
	return true;
}

void main() {
	if (gl_LocalInvocationIndex == 0) {
		shared_mask[0] = 0;
		shared_mask[1] = 0;
	}
	barrier();

	uint instance = gl_GlobalInvocationID.x;
	if (instance < params.instance_count && is_visible(instance)) {
		atomicOr(shared_mask[gl_LocalInvocationIndex >> 5], 1u << (gl_LocalInvocationIndex & 31));
	}
	barrier();

	if (gl_LocalInvocationIndex == 0) {
		uint chunk = gl_WorkGroupID.x;
		chunks.data[chunk].mask[0] = shared_mask[0];
		chunks.data[chunk].mask[1] = shared_mask[1];
		chunks.data[chunk].count = uint(bitCount(shared_mask[0]) + bitCount(shared_mask[1]));
	}
}

#endif // MODE_CULL

#ifdef MODE_BLOCK

void main() {
	uint block = gl_GlobalInvocationID.x;
	uint begin = block * BLOCK_SIZE;
	uint end = min(begin + BLOCK_SIZE, get_chunk_count());
	if (begin >= end) {
		return;
	}
	uint sum = 0;
	for (uint i = begin; i < end; i++) {
		chunks.data[i].first = sum;
		sum += chunks.data[i].count;
	}
	blocks.data[block] = sum;
}

#endif // MODE_BLOCK

#ifdef MODE_TOTAL

void main() {
	uint block_count = (get_chunk_count() + BLOCK_SIZE - 1) / BLOCK_SIZE;
	uint sum = 0;
	for (uint i = 0; i < block_count; i++) {
		uint count = blocks.data[i];
		blocks.data[i] = sum;
		sum += count;
	}
	for (uint i = 0; i < params.command_count; i++) {
		commands.data[i * COMMAND_STRIDE + 1] = sum;
	}
}

#endif // MODE_TOTAL

#ifdef MODE_COPY

void copy_instance(uint p_from, uint p_to) {
	uint from = p_from * params.stride;
	uint to = p_to * params.stride;
	for (uint i = 0; i < params.stride; i++) {
		culled.data[to + i] = instances.data[from + i];
	}
}

void main() {
	uint chunk = gl_WorkGroupID.x;
	uint word = gl_LocalInvocationIndex >> 5;
	uint bit = 1u << (gl_LocalInvocationIndex & 31);
	uint mask = chunks.data[chunk].mask[word];
	if ((mask & bit) == 0) {
		return;
	}

	uint target = blocks.data[chunk / BLOCK_SIZE] + chunks.data[chunk].first + bitCount(mask & (bit - 1));
	if (word == 1) {
		target += bitCount(chunks.data[chunk].mask[0]);
	}

	uint instance = gl_GlobalInvocationID.x;
	copy_instance(params.current_offset + instance, target);
	if (params.previous_target != 0) {
		copy_instance(params.previous_offset + instance, params.previous_target + target);
	}
}

#endif // MODE_COPY
