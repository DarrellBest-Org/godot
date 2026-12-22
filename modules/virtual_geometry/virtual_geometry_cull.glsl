#[versions]

chunks = "#define MODE_CHUNKS";
chunk_args = "#define MODE_CHUNK_ARGS";
measure = "#define MODE_MEASURE";
budget = "#define MODE_BUDGET";
select = "#define MODE_SELECT";
commands = "#define MODE_COMMANDS";
copy = "#define MODE_COPY";
late = "#define MODE_LATE";
late_commands = "#define MODE_LATE_COMMANDS";

#[compute]

#version 450

#VERSION_DEFINES

// GPU cut of a VirtualMesh for many instances at once.
//
// Before the frame is drawn:
// chunks:     one thread per (chunk of 64 clusters, instance): lists the chunks
//             that can hold a cluster of the cut, so a distant copy skips nearly
//             all of its fine clusters.
// chunk_args: one thread: dispatch size of the passes over that list.
// measure:    one thread per listed cluster: adds its size to every error
//             threshold of a fixed ladder at which it is drawn.
// budget:     one thread: takes the finest threshold whose whole cut fits the
//             index pool, so a view that needs too much gets coarser, not holes.
//             Also notes the size of the cut a pool of the largest size allowed
//             would get, for the CPU to make the pool that large.
// select:     one thread per listed cluster: lists the clusters of the cut and
//             tests each against the camera frustum and last frame's depth.
// commands:   one thread per instance: gives it a range of the pool and writes
//             its draws. The range holds the whole cut, clusters that passed
//             ("early") first: shadows and other views draw all of it, the
//             camera only the start.
// copy:       one workgroup per listed cluster: copies its indices to the pool.
//
// With streaming, clusters come in pages and only some pages are loaded. select
// also notes how much each page is wanted, for the CPU to load later.
//
// After the depth prepass drew the early clusters:
// late:          tests the others against the depth just drawn, so nothing that
//                came into view is missing for a frame.
// late_commands: one thread per instance: draws those that can be seen.
// copy again, with params.late set: moves them next to the early ones.

#if defined(MODE_COPY)
layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;
#elif defined(MODE_CHUNK_ARGS) || defined(MODE_BUDGET)
layout(local_size_x = 1, local_size_y = 1, local_size_z = 1) in;
#else
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
#endif

#define LOD_STRIDE 10
#define RANGE_STRIDE 3
#define CULL_STRIDE 8
#define COMMAND_STRIDE 5
#define CHUNK_SIZE 64
#define THRESHOLDS 64
#define DISPATCH_ROW 1024 // One dimension may be limited to 65,535 workgroups.
#define NO_PARENT 3.0e38 // Stored as FLT_MAX.

// Share of the pool a finer cut may fill. Finer cuts must leave room, so a view
// at the limit settles on one threshold instead of flipping between two.
#define REFINE_FILL 0.85

#define STATE_EARLY 0
#define STATE_REJECTED 1 // Until the late pass, not seen by the camera.
#define STATE_LATE 2

#define FLAG_FRUSTUM 1
#define FLAG_OCCLUSION 2

// Each version declares only the buffers it uses, so no buffer is bound with
// two different usages in one compute list (dispatch arguments are only bound
// by the passes that write them).

layout(push_constant, std430) uniform Params {
	uint instance_count;
	uint cluster_count;
	uint chunk_count; // Per instance.
	uint max_chunks;
	uint max_visible;
	uint pool_capacity; // Triangles. This and max_visible follow what is wanted, up to:
	float pixels_per_unit; // 0 selects the root cut.
	uint orthogonal;
	uint flags;
	uint late; // copy: only what late moved.
	uint page_vertices; // 0 if every cluster is loaded, else clusters are in pages.
	uint page_indices;
	uint max_pool_capacity;
	uint max_max_visible;
	uint triangles_per_cluster; // Of the pool, for each entry of the visible list.
	uint pad;
}
params;

#if defined(MODE_CHUNKS) || defined(MODE_MEASURE) || defined(MODE_SELECT) || defined(MODE_LATE)
#define USE_INSTANCES
#endif
#if defined(MODE_MEASURE) || defined(MODE_SELECT)
#define USE_LOD
#endif
#if defined(MODE_SELECT) || defined(MODE_LATE)
#define USE_VISIBILITY
#endif

#if defined(USE_LOD) || defined(MODE_COPY)
#define NO_PAGE 0xFFFFFFFFu

layout(set = 0, binding = 17, std430) restrict readonly buffer ClusterPages {
	uvec2 data[]; // Its page, and that of the finer clusters it replaces.
}
cluster_pages;

layout(set = 0, binding = 18, std430) restrict readonly buffer PageSlots {
	uint data[]; // Where each page is, plus one; 0 if it is not loaded.
}
page_slots;
#endif

#if defined(MODE_BUDGET) || defined(MODE_SELECT)
layout(set = 0, binding = 19, std430) restrict buffer PageRequests {
	uint wanted_triangles; // Room the pool needs.
	uint pad0;
	uint pad1;
	uint pad2;
	uint data[]; // How much each page is wanted, 0 for not at all.
}
page_requests;
#endif

#ifdef USE_INSTANCES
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

vec3 to_view_origin(Instance instance, vec3 point) {
	vec4 p = vec4(point, 1.0);
	return vec3(dot(instance.row_x, p), dot(instance.row_y, p), dot(instance.row_z, p));
}
#endif

#if defined(MODE_CHUNKS) || defined(MODE_BUDGET) || defined(USE_LOD)
layout(set = 0, binding = 10, std140) uniform View {
	vec4 planes[6]; // Relative to the camera, normals out: a sphere is out when dot(n, c) - d > r.
	vec4 thresholds[THRESHOLDS / 4]; // Error ladder in pixels; the last one always gives the root cut.
}
view;

float threshold(uint k) {
	return view.thresholds[k >> 2][k & 3];
}
#endif

#ifdef MODE_CHUNKS
struct Chunk {
	vec4 sphere; // Holds the LOD spheres of the parents of all its clusters.
	vec4 error; // x: largest error of those parents.
};

layout(set = 0, binding = 14, std430) restrict readonly buffer Chunks {
	Chunk data[];
}
chunks;
#endif

#if defined(MODE_CHUNKS) || defined(MODE_CHUNK_ARGS) || defined(USE_LOD)
#ifdef MODE_CHUNKS
layout(set = 0, binding = 15, std430) restrict buffer Work {
#else
layout(set = 0, binding = 15, std430) restrict readonly buffer Work {
#endif
	uint count;
	uint pad0;
	uvec2 entries[]; // instance, chunk.
}
work;
#endif

#ifdef MODE_CHUNK_ARGS
layout(set = 0, binding = 16, std430) restrict writeonly buffer WorkArgs {
	uint x;
	uint y;
	uint z;
}
work_args;
#endif

#ifdef USE_LOD
layout(set = 0, binding = 0, std430) restrict readonly buffer ClusterLod {
	float data[];
}
cluster_lod;
#endif

#if defined(USE_LOD) || defined(MODE_COPY) || defined(MODE_LATE)
layout(set = 0, binding = 1, std430) restrict readonly buffer ClusterRange {
	int data[];
}
cluster_range;
#endif

#ifdef USE_VISIBILITY
layout(set = 0, binding = 2, std430) restrict readonly buffer ClusterCull {
	float data[];
}
cluster_cull;

// The depth to test against and the camera it was drawn with. For select that is
// last frame's, for late this frame's.
layout(set = 0, binding = 13, std140) uniform Occlusion {
	mat4 projection; // With depth correction and jitter: gives the drawn depth.
	vec4 view_rows[3]; // From positions relative to this frame's camera.
	vec2 screen_size;
	vec2 pyramid_size;
	float mip_count;
	float complete; // 1 if everything outside this view is hidden, 0 if unknown.
	float pad0;
	float pad1;
}
occlusion;

layout(set = 0, binding = 12) uniform sampler2D depth_pyramid;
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

#if !defined(MODE_CHUNKS) && !defined(MODE_CHUNK_ARGS) && !defined(MODE_MEASURE) && !defined(MODE_BUDGET)
struct Count { // Triangles per instance.
	uint early;
	uint rejected;
	uint late; // Part of rejected.
	uint hidden; // Part of rejected.
};

layout(set = 0, binding = 5, std430) restrict buffer Counts {
	Count data[];
}
counts;

layout(set = 0, binding = 6, std430) restrict buffer Visible {
	uint count;
	uint pool_used;
	uint pad0;
	uint pad1;
	uvec4 entries[]; // instance, cluster, first triangle in its part of the range, state.
}
visible;
#endif

#if defined(MODE_COMMANDS) || defined(MODE_COPY) || defined(MODE_LATE_COMMANDS)
layout(set = 0, binding = 8, std430) restrict buffer Commands {
	// Three sets of one draw per instance: everything, early, late. Each is
	// index count, instance count, first index, vertex offset, first instance.
	uint data[];
}
commands;

void write_command(uint set, uint inst, uint first, uint count) {
	uint base = (set * params.instance_count + inst) * COMMAND_STRIDE;
	commands.data[base + 0] = count;
	commands.data[base + 1] = count > 0 ? 1 : 0;
	commands.data[base + 2] = first;
	commands.data[base + 3] = 0;
	commands.data[base + 4] = inst;
}
#endif

#ifdef MODE_COMMANDS
layout(set = 0, binding = 11, std430) restrict writeonly buffer VisibleArgs {
	uint copy_x;
	uint copy_y;
	uint copy_z;
	uint late_x;
	uint late_y;
	uint late_z;
}
visible_args;
#endif

#if defined(MODE_BUDGET) || defined(USE_LOD)
layout(set = 0, binding = 7, std430) restrict buffer Budget {
	float threshold; // Chosen error threshold in pixels.
	uint previous; // Ladder step wanted the frame before plus one; 0 if there was none.
	float wanted_threshold; // The same with a pool of the largest size.
	uint pad0;
	// Size of the cut at each threshold, stored as differences to the one before.
	int triangles[THRESHOLDS + 1];
	int clusters[THRESHOLDS + 1];
}
budget;
#endif

float error_at(vec3 relative, float radius, float error, float scale) {
	error *= scale * params.pixels_per_unit;
	if (params.orthogonal != 0) {
		return error;
	}
	return error / max(length(relative) - radius * scale, 1e-6);
}

#ifdef USE_LOD
// Error of the cluster (or of its parent group, at base + 5) in pixels. The
// spheres nest and the errors grow towards the root, so this does too.
float error_in_pixels(uint base, Instance instance) {
	float error = cluster_lod.data[base + 4];
	if (error >= NO_PARENT) {
		return error;
	}
	vec3 center = vec3(cluster_lod.data[base], cluster_lod.data[base + 1], cluster_lod.data[base + 2]);
	return error_at(to_view_origin(instance, center), cluster_lod.data[base + 3], error, instance.scale.x);
}

// A page that is not loaded can't be drawn. Its clusters count as if what
// replaces them had no error, and what replaces them as fine enough at any
// error. Both sides see the same page, so the cut has neither holes nor cracks.
void hide_missing(uint cluster, inout float self_error, inout float parent_error) {
	if (params.page_vertices == 0) {
		return;
	}
	uvec2 pages = cluster_pages.data[cluster];
	if (page_slots.data[pages.x] == 0) {
		parent_error = 0.0;
	}
	if (pages.y != NO_PAGE && page_slots.data[pages.y] == 0) {
		self_error = 0.0;
	}
}
#endif

#ifdef USE_VISIBILITY

#define SEEN 0
#define OUTSIDE 1
#define HIDDEN 2

// Tests the cube around a sphere against the depth pyramid. Only says the
// sphere is out of sight when all of it is.
uint test_depth(vec3 relative, float radius) {
	vec4 p = vec4(relative, 1.0);
	vec3 center = vec3(dot(occlusion.view_rows[0], p), dot(occlusion.view_rows[1], p), dot(occlusion.view_rows[2], p));
	vec3 low = vec3(1e30);
	vec3 high = vec3(-1e30);
	uint behind = 0;
	for (uint i = 0; i < 8; i++) {
		vec3 corner = center + radius * vec3((i & 1) != 0 ? 1.0 : -1.0, (i & 2) != 0 ? 1.0 : -1.0, (i & 4) != 0 ? 1.0 : -1.0);
		vec4 clip = occlusion.projection * vec4(corner, 1.0);
		if (clip.w <= 1e-5) {
			behind++;
			continue;
		}
		vec3 ndc = clip.xyz / clip.w;
		low = min(low, ndc);
		high = max(high, ndc);
	}
	if (behind == 8) {
		return OUTSIDE;
	}
	if (behind > 0) {
		return SEEN;
	}
	// A pixel of slack for jitter and rounding.
	vec2 slack = 2.0 / occlusion.screen_size;
	low.xy -= slack;
	high.xy += slack;
	if (any(greaterThan(low.xy, vec2(1.0))) || any(lessThan(high.xy, vec2(-1.0)))) {
		return OUTSIDE;
	}
	if (occlusion.complete == 0.0 && (any(lessThan(low.xy, vec2(-1.0))) || any(greaterThan(high.xy, vec2(1.0))))) {
		return SEEN; // Partly where the pyramid has nothing to say.
	}
	vec2 from = clamp(low.xy * 0.5 + 0.5, 0.0, 1.0) * occlusion.pyramid_size;
	vec2 to = clamp(high.xy * 0.5 + 0.5, 0.0, 1.0) * occlusion.pyramid_size;
	// The mip where the rectangle is at most one texel wide touches at most 2x2.
	float size = max(max(to.x - from.x, to.y - from.y), 1.0);
	int mip = int(min(ceil(log2(size)), occlusion.mip_count - 1.0));
	ivec2 limit = max(ivec2(occlusion.pyramid_size) >> mip, ivec2(1)) - 1;
	ivec2 a = min(ivec2(from) >> mip, limit);
	ivec2 b = min(ivec2(to) >> mip, limit);
	float farthest = min(
			min(texelFetch(depth_pyramid, a, mip).x, texelFetch(depth_pyramid, ivec2(b.x, a.y), mip).x),
			min(texelFetch(depth_pyramid, ivec2(a.x, b.y), mip).x, texelFetch(depth_pyramid, b, mip).x));
	return high.z < farthest ? HIDDEN : SEEN; // Reversed Z: the nearest point has the largest depth.
}

void cluster_sphere(uint cluster, Instance instance, out vec3 relative, out float radius) {
	uint base = cluster * CULL_STRIDE;
	relative = to_view_origin(instance, vec3(cluster_cull.data[base], cluster_cull.data[base + 1], cluster_cull.data[base + 2]));
	radius = cluster_cull.data[base + 3] * instance.scale.x;
}

#endif

#ifdef MODE_CHUNKS

void main() {
	uint chunk = gl_GlobalInvocationID.x;
	uint inst = gl_GlobalInvocationID.y;
	if (chunk >= params.chunk_count) {
		return;
	}
	Chunk c = chunks.data[chunk];
	if (c.error.x < NO_PARENT) {
		// If even the parents are fine enough everywhere, so is something coarser.
		Instance instance = instances.data[inst];
		if (error_at(to_view_origin(instance, c.sphere.xyz), c.sphere.w, c.error.x, instance.scale.x) <= threshold(0)) {
			return;
		}
	}
	work.entries[atomicAdd(work.count, 1)] = uvec2(inst, chunk);
}

#endif

#ifdef MODE_CHUNK_ARGS

void main() {
	work_args.x = min(work.count, DISPATCH_ROW);
	work_args.y = (work.count + DISPATCH_ROW - 1) / DISPATCH_ROW;
	work_args.z = 1;
}

#endif

#ifdef USE_LOD

bool next_cluster(out uint inst, out uint cluster) {
	uint item = gl_WorkGroupID.y * DISPATCH_ROW + gl_WorkGroupID.x;
	if (item >= work.count) {
		return false;
	}
	uvec2 entry = work.entries[item];
	inst = entry.x;
	cluster = entry.y * CHUNK_SIZE + gl_LocalInvocationID.x;
	return cluster < params.cluster_count;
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
	uint inst;
	uint cluster;
	if (!next_cluster(inst, cluster)) {
		return;
	}
	Instance instance = instances.data[inst];
	uint lod = cluster * LOD_STRIDE;
	float self_error = error_in_pixels(lod, instance);
	float parent_error = error_in_pixels(lod + 5, instance);
	hide_missing(cluster, self_error, parent_error);
	uint from = first_accepting(self_error);
	uint to = first_accepting(parent_error);
	if (from >= to) {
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
	uint wanted = THRESHOLDS;
	uint previous = budget.previous == 0 ? 0 : budget.previous - 1;
	uint triangles = 0;
	uint clusters = 0;
	for (uint k = 0; k < THRESHOLDS; k++) {
		triangles += uint(budget.triangles[k]);
		clusters += uint(budget.clusters[k]);
		// The cluster tests come first: they also rule out a wrapped triangle count.
		if (wanted == THRESHOLDS) {
			uint limit = k >= previous ? params.max_pool_capacity : uint(float(params.max_pool_capacity) * REFINE_FILL);
			if (clusters <= params.max_max_visible && triangles <= limit) {
				wanted = k;
				page_requests.wanted_triangles = max(triangles, clusters * params.triangles_per_cluster);
			}
		}
		if (wanted != THRESHOLDS && clusters <= params.max_visible && triangles <= params.pool_capacity) {
			chosen = k;
			break;
		}
	}
	wanted = min(wanted, THRESHOLDS - 1);
	budget.previous = wanted + 1;
	budget.wanted_threshold = threshold(wanted);
	budget.threshold = threshold(chosen);
}

#endif

#ifdef MODE_SELECT

void main() {
	uint inst;
	uint cluster;
	if (!next_cluster(inst, cluster)) {
		return;
	}
	Instance instance = instances.data[inst];
	uint lod = cluster * LOD_STRIDE;
	float self_error = error_in_pixels(lod, instance);
	float parent_error = error_in_pixels(lod + 5, instance);
	if (parent_error <= budget.wanted_threshold) {
		return; // At least as fine as the threshold of this frame.
	}

	vec3 relative;
	float radius;
	cluster_sphere(cluster, instance, relative, radius);
	bool seen = true;
	if ((params.flags & FLAG_FRUSTUM) != 0) {
		for (int i = 0; i < 6; i++) {
			if (dot(view.planes[i].xyz, relative) - view.planes[i].w > radius) {
				seen = false;
			}
		}
	}

	if (params.page_vertices != 0) {
		// Wanted by the pixels the picture is off without it, in steps of 1/64 octave
		// from 1/16 pixel, so the pages of all meshes can be compared. Errors grow
		// towards the root, so coarser pages are wanted more.
		float wanted = 1.0 + 64.0 * log2(max(parent_error, 0.0625) * 16.0);
		if (!seen) {
			wanted -= 128.0; // Only shadows and other views draw it: a quarter of the detail will do.
		}
		atomicMax(page_requests.data[cluster_pages.data[cluster].x], uint(clamp(wanted, 1.0, 65535.0)));
	}
	hide_missing(cluster, self_error, parent_error);
	if (self_error > budget.threshold || parent_error <= budget.threshold) {
		return;
	}
	if (seen && (params.flags & FLAG_OCCLUSION) != 0) {
		seen = test_depth(relative, radius) != HIDDEN;
	}

	uint slot = atomicAdd(visible.count, 1);
	if (slot >= params.max_visible) {
		return; // Can't happen after budget; never write past the list.
	}
	uint triangles = uint(cluster_range.data[cluster * RANGE_STRIDE + 1]) / 3;
	uint first = seen ? atomicAdd(counts.data[inst].early, triangles) : atomicAdd(counts.data[inst].rejected, triangles);
	visible.entries[slot] = uvec4(inst, cluster, first, seen ? STATE_EARLY : STATE_REJECTED);
}

#endif

#ifdef MODE_COMMANDS

void main() {
	uint inst = gl_GlobalInvocationID.x;
	if (inst == 0) {
		uint count = min(visible.count, params.max_visible);
		visible_args.copy_x = min(count, DISPATCH_ROW);
		visible_args.copy_y = (count + DISPATCH_ROW - 1) / DISPATCH_ROW;
		visible_args.copy_z = 1;
		visible_args.late_x = (count + 63) / 64;
		visible_args.late_y = 1;
		visible_args.late_z = 1;
	}
	if (inst >= params.instance_count) {
		return;
	}
	uint early = counts.data[inst].early * 3;
	uint total = early + counts.data[inst].rejected * 3;
	uint first = atomicAdd(visible.pool_used, total);
	if (first + total > params.pool_capacity * 3) {
		early = 0; // Can't happen after budget; never draw or write past the pool.
		total = 0;
	}
	write_command(0, inst, first, total);
	write_command(1, inst, first, early);
	write_command(2, inst, first + early, 0);
}

#endif

#ifdef MODE_COPY

void main() {
	uint slot = gl_WorkGroupID.y * DISPATCH_ROW + gl_WorkGroupID.x;
	if (slot >= min(visible.count, params.max_visible)) {
		return;
	}
	uvec4 entry = visible.entries[slot];
	uint inst = entry.x;
	if (params.late != 0 && (entry.w == STATE_EARLY || counts.data[inst].late == 0)) {
		return; // Still in place.
	}
	uint first = entry.z * 3 + (entry.w == STATE_EARLY ? 0 : counts.data[inst].early * 3);
	uint total = commands.data[inst * COMMAND_STRIDE + 0];
	uint base = commands.data[inst * COMMAND_STRIDE + 2];
	uint range = entry.y * RANGE_STRIDE;
	uint offset = uint(cluster_range.data[range]);
	uint count = uint(cluster_range.data[range + 1]);
	uint slot_of_page = 0;
	if (params.page_vertices != 0) {
		slot_of_page = page_slots.data[cluster_pages.data[entry.y].x] - 1;
		offset += slot_of_page * params.page_indices;
	}
	for (uint k = gl_LocalInvocationID.x; k < count; k += 128) {
		if (first + k >= total) {
			break;
		}
		uint index;
		if (params.page_vertices != 0) {
			// Two 16-bit indices per integer, counted from the page's first vertex.
			uint at = offset + k;
			index = slot_of_page * params.page_vertices + ((cluster_indices.data[at >> 1] >> ((at & 1) * 16)) & 0xFFFF);
		} else {
			index = cluster_indices.data[offset + k];
		}
		pool.data[base + first + k] = index;
	}
}

#endif

#ifdef MODE_LATE

void main() {
	uint slot = gl_GlobalInvocationID.x;
	if (slot >= min(visible.count, params.max_visible)) {
		return;
	}
	uvec4 entry = visible.entries[slot];
	if (entry.w == STATE_EARLY) {
		return;
	}
	uint inst = entry.x;
	vec3 relative;
	float radius;
	cluster_sphere(entry.y, instances.data[inst], relative, radius);
	uint triangles = uint(cluster_range.data[entry.y * RANGE_STRIDE + 1]) / 3;
	// Reorders the rejected part: seen ones from its start, the rest from its end.
	if (test_depth(relative, radius) == SEEN) {
		entry.z = atomicAdd(counts.data[inst].late, triangles);
		entry.w = STATE_LATE;
	} else {
		entry.z = counts.data[inst].rejected - triangles - atomicAdd(counts.data[inst].hidden, triangles);
	}
	visible.entries[slot] = entry;
}

#endif

#ifdef MODE_LATE_COMMANDS

void main() {
	uint inst = gl_GlobalInvocationID.x;
	if (inst >= params.instance_count) {
		return;
	}
	uint base = commands.data[inst * COMMAND_STRIDE + 2];
	uint total = commands.data[inst * COMMAND_STRIDE + 0];
	uint late = total == 0 ? 0 : counts.data[inst].late * 3;
	write_command(2, inst, base + counts.data[inst].early * 3, late);
}

#endif
