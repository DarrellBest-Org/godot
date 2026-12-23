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
// With SKINNED, every instance has a pose. The place and the error of a cluster are
// bounds for what its bones do to it, the same ones as in VirtualMesh.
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

struct Group { // Clusters that are replaced together.
	float x; // The sphere the error of what replaces them is seen from.
	float y;
	float z;
	float radius;
	float error;
	uint page; // Of these clusters.
};

layout(set = 0, binding = 0, std430) restrict readonly buffer Groups {
	Group data[];
}
groups;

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

#ifdef SKINNED
layout(set = 0, binding = 20, std430) restrict readonly buffer Poses {
	uint first; // Pose in skin.data; the others follow.
	uint stride;
	uint bone_count;
	uint chunk_skin; // First chunk in cluster_skin.data.
	vec4 cameras[]; // For each instance the camera in its space, and how uneven its scale is.
}
poses;

layout(set = 0, binding = 21, std430) restrict readonly buffer Skin {
	// A pose is the rows of the bones' transforms, how much each bone stretches, and
	// how far each pair of bones pulls the surface apart.
	vec4 data[];
}
skin;

layout(set = 0, binding = 22, std430) restrict readonly buffer ClusterSkin {
	uint data[]; // As in VirtualMesh, and the same for the parents of each chunk.
}
cluster_skin;

vec4 get_bone_row(uint pose, uint bone, uint row) {
	return skin.data[pose + bone * 3 + row];
}

float get_stretch(uint pose, uint bone) {
	return skin.data[pose + poses.bone_count * 3 + (bone >> 2)][bone & 3];
}

vec3 move_by_bone(uint pose, uint bone, vec3 point) {
	vec4 p = vec4(point, 1.0);
	return vec3(dot(get_bone_row(pose, bone, 0), p), dot(get_bone_row(pose, bone, 1), p), dot(get_bone_row(pose, bone, 2), p));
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

#if defined(USE_LOD) || defined(MODE_COPY) || defined(MODE_LATE)
struct Cluster {
	uint finer; // The group it replaces.
	uint group; // The one it is in.
	uint first_index; // In its page, if there are pages.
	uint index_count;
};

layout(set = 0, binding = 1, std430) restrict readonly buffer Clusters {
	Cluster data[];
}
clusters;
#endif

#ifdef USE_VISIBILITY
layout(set = 0, binding = 2, std430) restrict readonly buffer ClusterSpheres {
	vec4 data[];
}
cluster_spheres;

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

#if defined(SKINNED) && !defined(MODE_LATE)
layout(set = 0, binding = 23, std430) restrict readonly buffer ClusterBend {
	float data[]; // As cluster_skin.
}
cluster_bend;

// VirtualMesh::_posed_error_acceptable() explains it. An error that is in two
// clusters has to come out the same, so the compiler may not reorder this.
float posed_error(vec3 center, float radius, float error, uint skin_at, uint bend_at, uint inst) {
	if (error >= NO_PARENT) {
		return error;
	}
	uint pose = poses.first + inst * poses.stride;
	uint list = cluster_skin.data[skin_at];
	uint bone_count = cluster_skin.data[skin_at + 1];
	uint pair_count = cluster_skin.data[skin_at + 2];
	precise float stretch = 0.0;
	precise vec3 from = vec3(1e30);
	precise vec3 to = vec3(-1e30);
	// Of the rows. Each component of these vectors is for one column.
	vec3 least[3] = vec3[3](vec3(1e30), vec3(1e30), vec3(1e30));
	vec3 most[3] = vec3[3](vec3(-1e30), vec3(-1e30), vec3(-1e30));
	for (uint i = 0; i < bone_count; i++) {
		uint bone = cluster_skin.data[list + i];
		precise vec3 moved = move_by_bone(pose, bone, center);
		float bone_stretch = get_stretch(pose, bone);
		precise float extent = bone_stretch * radius;
		from = min(from, moved - extent);
		to = max(to, moved + extent);
		stretch = max(stretch, bone_stretch);
		for (uint row = 0; row < 3; row++) {
			vec3 basis = get_bone_row(pose, bone, row).xyz;
			least[row] = min(least[row], basis);
			most[row] = max(most[row], basis);
		}
	}
	float spread = 0.0;
	uint spreads = pose + poses.bone_count * 3 + (poses.bone_count + 3) / 4;
	for (uint i = 0; i < pair_count; i++) {
		uint pair = cluster_skin.data[list + bone_count + i];
		spread = max(spread, skin.data[spreads + (pair >> 2)][pair & 3]);
	}
	precise vec3 x = most[0] - least[0];
	precise vec3 y = most[1] - least[1];
	precise vec3 z = most[2] - least[2];
	precise vec3 turn = sqrt(x * x + y * y + z * z);
	precise vec3 bend = vec3(cluster_bend.data[bend_at], cluster_bend.data[bend_at + 1], cluster_bend.data[bend_at + 2]);
	precise float posed = error * sqrt(stretch * stretch + spread * spread) + dot(bend, turn);
	posed *= params.pixels_per_unit;
	if (params.orthogonal != 0) {
		return posed * instances.data[inst].scale.x;
	}
	vec4 camera = poses.cameras[inst];
	precise float distance_to_it;
	if (bone_count == 1) {
		distance_to_it = distance(camera.xyz, (from + to) * 0.5) - stretch * radius;
	} else {
		distance_to_it = distance(camera.xyz, clamp(camera.xyz, from, to));
	}
	precise float result = posed * camera.w / max(distance_to_it, 1e-6);
	return result;
}
#endif

#ifdef USE_LOD
// Error in pixels of what replaces a group. The spheres nest and the errors grow
// towards the root, so this does too.
float error_in_pixels(Group group, Instance instance) {
	if (group.error >= NO_PARENT) {
		return group.error;
	}
	return error_at(to_view_origin(instance, vec3(group.x, group.y, group.z)), group.radius, group.error, instance.scale.x);
}

void get_errors(uint cluster, uint inst, Group finer, Group group, out float self_error, out float parent_error) {
#ifdef SKINNED
	self_error = posed_error(vec3(finer.x, finer.y, finer.z), finer.radius, finer.error, cluster * 6, cluster * 6, inst);
	parent_error = posed_error(vec3(group.x, group.y, group.z), group.radius, group.error, cluster * 6 + 3, cluster * 6 + 3, inst);
#else
	self_error = error_in_pixels(finer, instances.data[inst]);
	parent_error = error_in_pixels(group, instances.data[inst]);
#endif
}

// A page that is not loaded can't be drawn. Its clusters count as if what
// replaces them had no error, and what replaces them as fine enough at any
// error. Both sides see the same page, so the cut has neither holes nor cracks.
void hide_missing(uint page, uint finer_page, inout float self_error, inout float parent_error) {
	if (params.page_vertices == 0) {
		return;
	}
	if (page_slots.data[page] == 0) {
		parent_error = 0.0;
	}
	if (finer_page != NO_PAGE && page_slots.data[finer_page] == 0) {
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

void cluster_sphere(uint cluster, uint inst, out vec3 relative, out float radius) {
	Instance instance = instances.data[inst];
	vec4 sphere = cluster_spheres.data[cluster];
#ifdef SKINNED
	// Every vertex ends up between where its bones move it, so a sphere around the
	// spheres they make of this one holds it.
	uint pose = poses.first + inst * poses.stride;
	uint list = cluster_skin.data[cluster * 6];
	uint bone_count = cluster_skin.data[cluster * 6 + 1];
	vec3 from = vec3(1e30);
	vec3 to = vec3(-1e30);
	for (uint i = 0; i < bone_count; i++) {
		uint bone = cluster_skin.data[list + i];
		vec3 moved = move_by_bone(pose, bone, sphere.xyz);
		float extent = get_stretch(pose, bone) * sphere.w;
		from = min(from, moved - extent);
		to = max(to, moved + extent);
	}
	vec3 center = (from + to) * 0.5;
	float posed_radius = 0.0;
	for (uint i = 0; i < bone_count; i++) {
		uint bone = cluster_skin.data[list + i];
		posed_radius = max(posed_radius, distance(center, move_by_bone(pose, bone, sphere.xyz)) + get_stretch(pose, bone) * sphere.w);
	}
	// The weights are rounded to 16 bits, so they don't quite add up to one.
	sphere = vec4(center, posed_radius + (length(center) + posed_radius) * 2e-4);
#endif
	relative = to_view_origin(instance, sphere.xyz);
	radius = sphere.w * instance.scale.x;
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
#ifdef SKINNED
		float error = posed_error(c.sphere.xyz, c.sphere.w, c.error.x, poses.chunk_skin + chunk * 3, params.cluster_count * 6 + chunk * 3, inst);
#else
		Instance instance = instances.data[inst];
		float error = error_at(to_view_origin(instance, c.sphere.xyz), c.sphere.w, c.error.x, instance.scale.x);
#endif
		if (error <= threshold(0)) {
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
	Cluster c = clusters.data[cluster];
	Group finer = groups.data[c.finer];
	Group group = groups.data[c.group];
	float self_error;
	float parent_error;
	get_errors(cluster, inst, finer, group, self_error, parent_error);
	hide_missing(group.page, finer.page, self_error, parent_error);
	uint from = first_accepting(self_error);
	uint to = first_accepting(parent_error);
	if (from >= to) {
		return;
	}
	int triangles = int(c.index_count / 3);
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
	Cluster c = clusters.data[cluster];
	Group finer = groups.data[c.finer];
	Group group = groups.data[c.group];
	float self_error;
	float parent_error;
	get_errors(cluster, inst, finer, group, self_error, parent_error);
	if (parent_error <= budget.wanted_threshold) {
		return; // At least as fine as the threshold of this frame.
	}

	vec3 relative;
	float radius;
	cluster_sphere(cluster, inst, relative, radius);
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
		atomicMax(page_requests.data[group.page], uint(clamp(wanted, 1.0, 65535.0)));
	}
	hide_missing(group.page, finer.page, self_error, parent_error);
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
	uint triangles = c.index_count / 3;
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
	Cluster c = clusters.data[entry.y];
	uint offset = c.first_index;
	uint count = c.index_count;
	uint slot_of_page = 0;
	if (params.page_vertices != 0) {
		slot_of_page = page_slots.data[groups.data[c.group].page] - 1;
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
	cluster_sphere(entry.y, inst, relative, radius);
	uint triangles = clusters.data[entry.y].index_count / 3;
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
