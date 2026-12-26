/**************************************************************************/
/*  virtual_geometry_culler.h                                             */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#pragma once

#include "virtual_geometry_pages.h"

#include "core/math/transform_3d.h"
#include "core/templates/hashfuncs.h"
#include "core/templates/safe_refcount.h"
#include "core/templates/vector.h"
#include "core/variant/variant.h"

// GPU side of VirtualMultiMeshInstance3D: picks and culls the clusters of one
// node with compute passes (virtual_geometry_cull.glsl) and keeps a depth
// pyramid per render target for the occlusion tests. Everything here runs on the
// render thread; only the statistics may be read from elsewhere.
namespace VirtualGeometryCuller {

// Push constant of every pass; the same layout is in the shader.
struct PushConstant {
	uint32_t instance_count = 0;
	uint32_t cluster_count = 0;
	uint32_t chunk_count = 0;
	uint32_t max_chunks = 0;
	uint32_t max_visible = 0; // Set by the culler, as the next one.
	uint32_t pool_capacity = 0;
	float pixels_per_unit = 0.0f; // 0 selects the root cut.
	uint32_t orthogonal = 0;
	uint32_t flags = 0;
	uint32_t late = 0;
	uint32_t page_vertices = 0; // 0 without streaming.
	uint32_t page_indices = 0;
	uint32_t max_pool_capacity = 0; // The culler sets the rest too.
	uint32_t max_max_visible = 0;
	uint32_t triangles_per_cluster = 0;
	uint32_t pad = 0;
};
static_assert(sizeof(PushConstant) == 64);

enum CullFlags {
	FLAG_FRUSTUM = 1,
	FLAG_OCCLUSION = 2,
	FLAG_CAMERA_GUESSED = 4, // The viewport may be drawn with another camera.
};

// The GPU picks an error threshold from this ladder to fit the budget. The steps
// are small so that a change of threshold changes little on screen.
constexpr uint32_t THRESHOLDS = 64;
constexpr float THRESHOLDS_PER_OCTAVE = 6.0f;

constexpr uint32_t CHUNK_SIZE = 64; // Clusters skipped or tested together.
constexpr uint32_t CHUNK_STRIDE = 8; // Floats: sphere, error, padding.
constexpr uint32_t INSTANCE_STRIDE = 16; // Floats: camera-relative rows, largest scale.
constexpr uint32_t VIEW_SIZE = (6 * 4 + THRESHOLDS) * sizeof(float); // Planes, thresholds.
constexpr uint32_t HEADER_SIZE = sizeof(PushConstant) + VIEW_SIZE; // Of the frame data, before the instances.
constexpr uint32_t MAX_INSTANCES = 32767; // The camera takes two draws for each; 65,535 is what every device has.
constexpr uint32_t DISPATCH_LIMIT = 65535; // Workgroups per dimension that every device has.

// Filled when stats are on, with a readback that stalls.
struct Stats {
	SafeNumeric<uint32_t> triangles; // Drawn for the camera.
	SafeNumeric<uint32_t> cut_triangles; // In the whole cut.
	SafeNumeric<uint32_t> clusters; // In the whole cut.
	SafeNumeric<uint32_t> error_bits; // A float.
	SafeNumeric<uint32_t> loaded_pages; // This and the next are kept up to date without stats too.
	SafeNumeric<uint32_t> slots; // Pages there is room for.
	SafeFlag settled; // Nothing is still to be loaded, and the pool has the size the cut needs.
};

// Clusters that are replaced together; the same layout is in the shader. Many
// clusters share one, which takes far less than a copy for each.
struct Group {
	float sphere[4] = {}; // Center and radius, where the error is seen from.
	float error = 0.0f; // Of what replaces them.
	uint32_t page = VirtualGeometryPages::NO_PAGE;

	uint32_t hash() const { return hash_murmur3_buffer(this, sizeof(Group)); }
	bool operator==(const Group &p_other) const { return memcmp(this, &p_other, sizeof(Group)) == 0; }
};
static_assert(sizeof(Group) == 24);

// What the GPU has to know of the clusters.
struct Tables {
	PackedByteArray groups;
	PackedInt32Array clusters; // For each the group it replaces, its own, index offset and count.
	PackedFloat32Array spheres; // Around the vertices of each: center and radius.
	PackedFloat32Array chunks; // See build_chunks().

	uint64_t get_size() const { return groups.size() + (clusters.size() + spheres.size() + chunks.size()) * sizeof(float); } // In bytes.
};
constexpr uint32_t CLUSTER_STRIDE = 4;

// From the tables of a VirtualMesh. p_pages is null without streaming, else p_ranges are its ranges.
// With p_skinned, clusters without an error keep their spheres, as a pose can give them one.
Tables build_tables(const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedFloat32Array &p_cull, const VirtualGeometryPages *p_pages, bool p_skinned = false);

struct CutSettings {
	RID mesh;
	RID multimesh;
	uint32_t cluster_count = 0;
	uint32_t instance_count = 0;
	uint32_t min_triangles = 0; // Of the cut. The pool has room for these always,
	uint32_t max_triangles = 0; // and for up to these when they are wanted.
	uint32_t min_visible = 0; // Clusters of the cut, the same way.
	uint32_t max_visible = 0;
	bool read_stats = false;
	Ref<VirtualGeometryPages> pages; // Null without streaming.
	uint32_t slot_count = 0; // Pages the mesh has room for. Follows what is wanted, between:
	uint32_t min_slot_count = 0;
	uint32_t max_slot_count = 0;
	uint64_t mesh_size = 0; // Bytes of vertices and cluster indices that are always loaded, without streaming.
	// Zero if the mesh isn't skinned, or drawn in its bind pose.
	uint32_t bone_count = 0;
	uint32_t pose_stride = 0; // Of an instance, in vec4.
};

// Video memory of all cuts, in bytes. Any thread may read it.
struct MemoryUsage {
	SafeNumeric<uint64_t> pages; // Room for them, loaded or not.
	SafeNumeric<uint64_t> tables; // Of the clusters.
	SafeNumeric<uint64_t> pools; // The indices of the cuts, and the lists of their clusters.
	SafeNumeric<uint64_t> other; // Meshes that aren't streamed, depth pyramids and small buffers.
};
const MemoryUsage &get_memory_usage();

// Bones that move the clusters, for a cut with poses: the lists of VirtualMesh, with
// the same added for the parents of each chunk.
struct SkinTables {
	PackedInt32Array clusters;
	uint32_t first_chunk = 0; // In clusters.
};
SkinTables build_skin_tables(const PackedInt32Array &p_skin, uint32_t p_cluster_count);

// Bones and weights the way the vertex shader reads them.
PackedByteArray build_vertex_skin(const PackedInt32Array &p_bones, const PackedFloat32Array &p_weights);

struct Cut;

Cut *cut_create(const CutSettings &p_settings); // From any thread; the rest is for the render thread.
const Stats &cut_get_stats(const Cut *p_cut);

// Bytes of pages sent to the GPU per frame at most, for all cuts together. A larger page still goes.
constexpr uint32_t UPLOAD_LIMIT = 8 * 1024 * 1024;
// Bytes of pages being read from files at a time at most, for all cuts together.
constexpr uint32_t READ_LIMIT = 4 * UPLOAD_LIMIT;

// The cut is passed as an integer to fit in a Callable's bound arguments.
// p_previous is the cut this one replaces, or 0. Its mesh has to be there still.
void cut_init(uint64_t p_cut, uint64_t p_previous, const PackedByteArray &p_groups, const PackedInt32Array &p_clusters, const PackedFloat32Array &p_spheres, const PackedFloat32Array &p_chunks, const PackedInt32Array &p_indices);
// After cut_init(), for a cut with bones. With streaming, p_vertex_skin holds the root pages.
void cut_init_skin(uint64_t p_cut, const PackedByteArray &p_vertex_skin, const PackedInt32Array &p_cluster_skin, uint32_t p_first_chunk);
// After those: goes on with the pages that p_previous has loaded.
void cut_take_over_pages(uint64_t p_cut, uint64_t p_previous);
// The poses of all instances, in the layout of the shader. The buffer keeps two sets,
// as motion vectors need the ones of the frame before; p_set is the one to replace.
void cut_set_poses(uint64_t p_cut, const PackedFloat32Array &p_poses, uint32_t p_set);
// p_frame_data is a PushConstant, the frustum planes, the thresholds and the
// instances, all relative to p_eye. With bones, a vec4 for each instance follows. p_viewport is the only one culled for.
void cut_update(uint64_t p_cut, const PackedByteArray &p_frame_data, const Vector3 &p_eye, RID p_viewport);
void cut_free(uint64_t p_cut);
// Waits for the files still being read for cuts that are freed.
void finish_reads();

#ifdef TOOLS_ENABLED
// The shader baker packs the shaders that exist when it starts. These keep ours
// around for the time of an export, without compiling them.
void begin_export();
void end_export();
#endif

// For every CHUNK_SIZE clusters, the sphere around the LOD spheres of their
// parents and the largest error of those: an upper bound for all of them.
PackedFloat32Array build_chunks(const PackedFloat32Array &p_lod);

// How much the basis stretches a sphere's radius at most. Exact unless it is
// skewed (uneven scale on top of a rotation), then a little more.
float get_largest_stretch(const Basis &p_basis);

} // namespace VirtualGeometryCuller
