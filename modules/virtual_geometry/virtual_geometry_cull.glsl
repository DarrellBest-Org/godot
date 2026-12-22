#[versions]

measure = "#define MODE_MEASURE";
budget = "#define MODE_BUDGET";
select = "#define MODE_SELECT";
prefix = "#define MODE_PREFIX";
copy = "#define MODE_COPY";

#[compute]

#version 450

#VERSION_DEFINES

// GPU cut of a VirtualMesh for many instances at once.
// measure: one thread per (cluster, instance) (x, y): adds the cluster's size
//          to every error threshold of a fixed ladder at which it is drawn.
// budget:  one thread: takes the finest threshold whose whole cut fits the
//          index pool, so a view that needs too much gets coarser, not holes.
// select:  one thread per (cluster, instance): appends the clusters of the cut
//          at that threshold to a list and reserves their triangles.
// prefix:  one thread: packs every instance's triangles into the pool and
//          writes one indirect draw per instance (firstInstance = instance, so
//          the multimesh transform is read for it), plus copy's dispatch size.
// copy:    one workgroup per visible cluster: copies its indices to the pool.

#ifdef MODE_COPY
layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;
#elif defined(MODE_MEASURE) || defined(MODE_SELECT)
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
#else
layout(local_size_x = 1, local_size_y = 1, local_size_z = 1) in;
#endif

#define LOD_STRIDE 10
#define RANGE_STRIDE 3
#define CULL_STRIDE 8
#define THRESHOLDS 32
#define COPY_ROW 1024
#define NO_PARENT 3.0e38 // Stored as FLT_MAX.

// Each version declares only the buffers it uses, so no buffer is bound with
// two different usages in one compute list (the dispatch arguments are read
// indirectly by copy, so only prefix sees them as a storage buffer).

layout(push_constant, std430) uniform Params {
	uint instance_count;
	uint cluster_count;
	uint max_visible;
	uint pool_capacity; // Indices.
	float pixels_per_unit; // 0 selects the root cut.
	uint orthogonal;
	uint frustum_cull;
	uint pad;
}
params;

#if defined(MODE_MEASURE) || defined(MODE_SELECT)

layout(set = 0, binding = 0, std430) restrict readonly buffer ClusterLod {
	float data[];
}
cluster_lod;

layout(set = 0, binding = 2, std430) restrict readonly buffer ClusterCull {
	float data[];
}
cluster_cull;

struct Instance {
	vec4 row_x; // Rows of the 3x4 instance transform, relative to the camera.
	vec4 row_y;
	vec4 row_z;
	vec4 scale; // x: largest axis scale.
};

layout(set = 0, binding = 4, std430) restrict readonly buffer Instances {
	Instance data[];
}
instances;

#endif

#if defined(MODE_MEASURE) || defined(MODE_BUDGET) || defined(MODE_SELECT)
layout(set = 0, binding = 10, std140) uniform View {
	vec4 planes[6]; // Relative to the camera, normals out: a sphere is out when dot(n, c) - d > r.
	vec4 thresholds[THRESHOLDS / 4]; // Error ladder in pixels; the last one always gives the root cut.
}
view;

float threshold(uint k) {
	return view.thresholds[k >> 2][k & 3];
}
#endif

#if defined(MODE_MEASURE) || defined(MODE_SELECT) || defined(MODE_COPY)
layout(set = 0, binding = 1, std430) restrict readonly buffer ClusterRange {
	int data[];
}
cluster_range;
#endif

#ifdef MODE_COPY
layout(set = 0, binding = 3, std430) restrict readonly buffer ClusterIndices {
	uint data[];
}
cluster_indices;

layout(set = 0, binding = 9, std430) restrict writeonly buffer Pool {
	uint data[];
}
pool;
#endif

#if defined(MODE_SELECT) || defined(MODE_PREFIX)
layout(set = 0, binding = 5, std430) restrict buffer Counts {
	uint data[]; // Triangles reserved per instance.
}
counts;
#endif

#if defined(MODE_SELECT) || defined(MODE_PREFIX) || defined(MODE_COPY)
#ifdef MODE_COPY
layout(set = 0, binding = 6, std430) restrict readonly buffer Visible {
#else
layout(set = 0, binding = 6, std430) restrict buffer Visible {
#endif
	uint count;
	uint pad0;
	uint pad1;
	uint pad2;
	uvec4 entries[]; // instance, cluster, first triangle in the instance, unused.
}
visible;
#endif

#if defined(MODE_PREFIX) || defined(MODE_COPY)
layout(set = 0, binding = 7, std430) restrict buffer Bases {
	uint data[]; // First index of each instance in the pool.
}
bases;

layout(set = 0, binding = 8, std430) restrict buffer Commands {
	uint data[]; // Per instance: index count, instance count, first index, vertex offset, first instance.
}
commands;
#endif

#ifdef MODE_PREFIX
layout(set = 0, binding = 11, std430) restrict writeonly buffer DispatchArgs {
	uint x;
	uint y;
	uint z;
}
dispatch_args;
#endif

#if defined(MODE_MEASURE) || defined(MODE_BUDGET) || defined(MODE_SELECT)
layout(set = 0, binding = 12, std430) restrict buffer Budget {
	float threshold; // Chosen error threshold in pixels.
	uint pad0;
	uint pad1;
	uint pad2;
	// Size of the cut at each threshold, stored as differences to the one before.
	int triangles[THRESHOLDS + 1];
	int clusters[THRESHOLDS + 1];
}
budget;
#endif

#if defined(MODE_MEASURE) || defined(MODE_SELECT)

// Error of the cluster (or of its parent group, at base + 5) in pixels. The
// spheres nest and the errors grow towards the root, so this does too.
float error_in_pixels(uint base, Instance instance) {
	float error = cluster_lod.data[base + 4];
	if (error >= NO_PARENT) {
		return error;
	}
	float scale = instance.scale.x;
	error *= scale * params.pixels_per_unit;
	if (params.orthogonal != 0) {
		return error;
	}
	vec4 center = vec4(cluster_lod.data[base], cluster_lod.data[base + 1], cluster_lod.data[base + 2], 1.0);
	vec3 relative = vec3(dot(instance.row_x, center), dot(instance.row_y, center), dot(instance.row_z, center));
	return error / max(length(relative) - cluster_lod.data[base + 3] * scale, 1e-6);
}

bool in_frustum(uint cluster, Instance instance) {
	if (params.frustum_cull == 0) {
		return true;
	}
	uint base = cluster * CULL_STRIDE;
	vec4 center = vec4(cluster_cull.data[base], cluster_cull.data[base + 1], cluster_cull.data[base + 2], 1.0);
	vec3 relative = vec3(dot(instance.row_x, center), dot(instance.row_y, center), dot(instance.row_z, center));
	float radius = cluster_cull.data[base + 3] * instance.scale.x;
	for (int i = 0; i < 6; i++) {
		if (dot(view.planes[i].xyz, relative) - view.planes[i].w > radius) {
			return false;
		}
	}
	return true;
}

#endif

#ifdef MODE_MEASURE

// First threshold that accepts an error; THRESHOLDS if none does.
uint first_accepting(float error) {
	uint low = 0;
	uint high = THRESHOLDS;
	while (low < high) {
		uint middle = (low + high) / 2;
		if (threshold(middle) >= error) {
			high = middle;
		} else {
			low = middle + 1;
		}
	}
	return low;
}

void main() {
	uint cluster = gl_GlobalInvocationID.x;
	if (cluster >= params.cluster_count) {
		return;
	}
	Instance instance = instances.data[gl_GlobalInvocationID.y];
	uint lod = cluster * LOD_STRIDE;
	uint from = first_accepting(error_in_pixels(lod, instance));
	uint to = first_accepting(error_in_pixels(lod + 5, instance));
	if (from >= to || !in_frustum(cluster, instance)) {
		return;
	}
	int triangles = cluster_range.data[cluster * RANGE_STRIDE + 1] / 3;
	atomicAdd(budget.triangles[from], triangles);
	atomicAdd(budget.triangles[to], -triangles);
	atomicAdd(budget.clusters[from], 1);
	atomicAdd(budget.clusters[to], -1);
}

#endif

#ifdef MODE_BUDGET

void main() {
	// The last threshold is the root cut, which the pool is always big enough for.
	uint chosen = THRESHOLDS - 1;
	uint triangles = 0;
	uint clusters = 0;
	for (uint k = 0; k < THRESHOLDS; k++) {
		triangles += uint(budget.triangles[k]);
		clusters += uint(budget.clusters[k]);
		// The cluster test comes first: it also rules out a wrapped triangle count.
		if (clusters <= params.max_visible && triangles <= params.pool_capacity / 3) {
			chosen = k;
			break;
		}
	}
	budget.threshold = threshold(chosen);
}

#endif

#ifdef MODE_SELECT

void main() {
	uint cluster = gl_GlobalInvocationID.x;
	uint inst = gl_GlobalInvocationID.y;
	if (cluster >= params.cluster_count) {
		return;
	}
	Instance instance = instances.data[inst];
	uint lod = cluster * LOD_STRIDE;
	if (error_in_pixels(lod, instance) > budget.threshold || error_in_pixels(lod + 5, instance) <= budget.threshold) {
		return;
	}
	if (!in_frustum(cluster, instance)) {
		return;
	}
	uint slot = atomicAdd(visible.count, 1);
	if (slot >= params.max_visible) {
		return; // Can't happen after budget; never write past the list.
	}
	uint triangles = uint(cluster_range.data[cluster * RANGE_STRIDE + 1]) / 3;
	visible.entries[slot] = uvec4(inst, cluster, atomicAdd(counts.data[inst], triangles), 0);
}

#endif

#ifdef MODE_PREFIX

void main() {
	uint running = 0;
	for (uint i = 0; i < params.instance_count; i++) {
		uint granted = min(counts.data[i] * 3, params.pool_capacity - running);
		bases.data[i] = running;
		commands.data[i * 5 + 0] = granted;
		commands.data[i * 5 + 1] = granted > 0 ? 1 : 0;
		commands.data[i * 5 + 2] = running;
		commands.data[i * 5 + 3] = 0;
		commands.data[i * 5 + 4] = i;
		running += granted;
	}
	// In rows, because one dimension may be limited to 65,535 workgroups.
	uint count = min(visible.count, params.max_visible);
	dispatch_args.x = min(count, COPY_ROW);
	dispatch_args.y = (count + COPY_ROW - 1) / COPY_ROW;
	dispatch_args.z = 1;
}

#endif

#ifdef MODE_COPY

void main() {
	uint slot = gl_WorkGroupID.y * COPY_ROW + gl_WorkGroupID.x;
	if (slot >= min(visible.count, params.max_visible)) {
		return;
	}
	uvec4 entry = visible.entries[slot];
	uint inst = entry.x;
	uint range = entry.y * RANGE_STRIDE;
	uint offset = uint(cluster_range.data[range]);
	uint count = uint(cluster_range.data[range + 1]);
	uint granted = commands.data[inst * 5];
	for (uint k = gl_LocalInvocationID.x; k < count; k += 128) {
		uint local_index = entry.z * 3 + k;
		if (local_index < granted) {
			pool.data[bases.data[inst] + local_index] = cluster_indices.data[offset + k];
		}
	}
}

#endif
