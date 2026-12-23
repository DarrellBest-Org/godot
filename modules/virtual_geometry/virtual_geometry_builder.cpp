/**************************************************************************/
/*  virtual_geometry_builder.cpp                                          */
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

#include "virtual_geometry_builder.h"

#include "core/math/aabb.h"
#include "core/object/worker_thread_pool.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"

#include <meshoptimizer.h>

#include <cfloat>

namespace {

constexpr uint32_t ATTRIBUTE_COUNT = 5; // Normal xyz, UV xy.
constexpr uint32_t MAX_ATTRIBUTES = 32; // The simplifier's limit.
constexpr uint32_t MAX_BONE_CHANNELS = MAX_ATTRIBUTES - ATTRIBUTE_COUNT;

struct Mesh {
	const float *positions = nullptr; // xyz per vertex.
	const float *attributes = nullptr; // ATTRIBUTE_COUNT per vertex, or null.
	uint32_t vertex_count = 0;
	float area = 0.0f; // Of the source triangles.
	const uint32_t *position_remap = nullptr; // Vertex to first vertex at the same position.
	const VirtualGeometryBuilder::Skinning *skinning = nullptr;
	LocalVector<float> bone_reach;
	HashMap<uint64_t, uint32_t> pair_ids;
};

uint64_t pair_key(uint32_t p_a, uint32_t p_b) {
	return (uint64_t(MIN(p_a, p_b)) << 32) | MAX(p_a, p_b);
}

// The bones that move any corner of a triangle.
void triangle_bones(const VirtualGeometryBuilder::Skinning &p_skinning, const uint32_t *p_triangle, LocalVector<uint32_t> &r_bones) {
	r_bones.clear();
	for (int k = 0; k < 3; k++) {
		for (uint32_t i = 0; i < p_skinning.influences; i++) {
			const uint32_t at = p_triangle[k] * p_skinning.influences + i;
			if (p_skinning.weights[at] > 0.0f && !r_bones.has(p_skinning.bones[at])) {
				r_bones.push_back(p_skinning.bones[at]);
			}
		}
	}
}

// Finds the bones that meet, where, and how far they reach.
void find_bone_pairs(const uint32_t *p_indices, uint32_t p_index_count, uint32_t p_bone_count, Mesh &r_mesh, LocalVector<VirtualGeometryBuilder::BonePair> &r_pairs) {
	LocalVector<AABB> bounds;
	LocalVector<uint32_t> bones;
	for (uint32_t t = 0; t < p_index_count; t += 3) {
		triangle_bones(*r_mesh.skinning, p_indices + t, bones);
		for (uint32_t i = 0; i < bones.size(); i++) {
			for (uint32_t j = i + 1; j < bones.size(); j++) {
				const uint64_t key = pair_key(bones[i], bones[j]);
				const HashMap<uint64_t, uint32_t>::Iterator it = r_mesh.pair_ids.find(key);
				const uint32_t id = it ? it->value : r_pairs.size();
				for (int k = 0; k < 3; k++) {
					const float *p = r_mesh.positions + p_indices[t + k] * 3;
					const Vector3 position(p[0], p[1], p[2]);
					if (id == bounds.size()) {
						r_mesh.pair_ids.insert(key, id);
						VirtualGeometryBuilder::BonePair pair;
						pair.bones[0] = MIN(bones[i], bones[j]);
						pair.bones[1] = MAX(bones[i], bones[j]);
						r_pairs.push_back(pair);
						bounds.push_back(AABB(position, Vector3()));
					} else {
						bounds[id].expand_to(position);
					}
				}
			}
		}
	}
	// Never 0, even if all the triangles that bones share have no size.
	AABB all;
	for (uint32_t i = 0; i < bounds.size(); i++) {
		all = i == 0 ? bounds[i] : all.merge(bounds[i]);
	}
	const float least_reach = MAX(float(all.get_longest_axis_size()) * 1e-6f, 1e-15f);
	r_mesh.bone_reach.resize_initialized(p_bone_count);
	for (uint32_t i = 0; i < r_pairs.size(); i++) {
		r_pairs[i].center = bounds[i].get_center();
		r_pairs[i].radius = bounds[i].size.length() * 0.5f;
		for (int32_t bone : r_pairs[i].bones) {
			r_mesh.bone_reach[bone] = MAX(MAX(r_mesh.bone_reach[bone], r_pairs[i].radius), least_reach);
		}
	}
	for (VirtualGeometryBuilder::BonePair &pair : r_pairs) {
		pair.reach = MIN(r_mesh.bone_reach[pair.bones[0]], r_mesh.bone_reach[pair.bones[1]]);
	}
}

// The skinned surface under a triangle is curved if the weights of its corners differ.
// In the middle of an edge it is a quarter of the difference between the weights, times
// what the difference between the bones' transforms makes of the edge, off the triangle.
// Weight that leaves one bone goes to another one: with the pairs of bones that takes,
// the whole is at most what the pair that differs most would make of all of the weight.
void add_bends(const Mesh &p_mesh, const uint32_t *p_triangle, HashMap<uint64_t, float> &r_bends) {
	const VirtualGeometryBuilder::Skinning &skinning = *p_mesh.skinning;
	struct Change {
		uint32_t bone;
		float weight;
	};
	for (int k = 0; k < 3; k++) {
		const uint32_t ends[2] = { p_triangle[k], p_triangle[(k + 1) % 3] };
		LocalVector<Change> changes[2]; // What each end has more of.
		float difference = 0.0f;
		for (int e = 0; e < 2; e++) {
			for (uint32_t i = 0; i < skinning.influences; i++) {
				const int32_t bone = skinning.bones[ends[e] * skinning.influences + i];
				float weight = 0.0f;
				bool listed = false; // A vertex can have a bone twice.
				for (uint32_t j = 0; j < skinning.influences; j++) {
					if (skinning.bones[ends[e] * skinning.influences + j] == bone) {
						weight += skinning.weights[ends[e] * skinning.influences + j];
						listed = listed || j < i;
					}
					if (skinning.bones[ends[1 - e] * skinning.influences + j] == bone) {
						weight -= skinning.weights[ends[1 - e] * skinning.influences + j];
					}
				}
				if (weight > 0.0f && !listed) {
					changes[e].push_back({ uint32_t(bone), weight });
					difference += weight * 0.5f;
				}
			}
		}
		const float *a = p_mesh.positions + ends[0] * 3;
		const float *b = p_mesh.positions + ends[1] * 3;
		const float bend = Vector3(a[0] - b[0], a[1] - b[1], a[2] - b[2]).length() * (difference * 0.25f);
		uint32_t at[2] = {};
		while (at[0] < changes[0].size() && at[1] < changes[1].size()) {
			Change &from = changes[0][at[0]];
			Change &to = changes[1][at[1]];
			float &largest = r_bends[pair_key(from.bone, to.bone)];
			largest = MAX(largest, bend);
			const float moved = MIN(from.weight, to.weight);
			from.weight -= moved;
			to.weight -= moved;
			at[0] += from.weight <= 0.0f ? 1 : 0;
			at[1] += to.weight <= 0.0f ? 1 : 0;
		}
	}
}

struct SkinList {
	LocalVector<uint32_t> bones; // Sorted, like the pairs.
	LocalVector<uint32_t> pairs;
	LocalVector<float> bends; // Of each pair.

	void sort_unique() {
		bones.sort();
		uint32_t count = 0;
		for (uint32_t i = 0; i < bones.size(); i++) {
			if (i == 0 || bones[count - 1] != bones[i]) {
				bones[count++] = bones[i];
			}
		}
		bones.resize(count);
	}

	void add_pairs(const HashMap<uint32_t, float> &p_bends) {
		for (const KeyValue<uint32_t, float> &E : p_bends) {
			pairs.push_back(E.key);
		}
		pairs.sort();
		for (uint32_t pair : pairs) {
			bends.push_back(p_bends[pair]);
		}
	}

	void store(LocalVector<uint32_t> &r_lists, VirtualGeometryBuilder::Sphere &r_sphere) const {
		r_sphere.skin_offset = r_lists.size();
		r_sphere.bone_count = bones.size();
		r_sphere.pair_count = pairs.size();
		for (uint32_t bone : bones) {
			r_lists.push_back(bone);
		}
		for (uint32_t pair : pairs) {
			r_lists.push_back(pair);
		}
		for (float bend : bends) {
			r_lists.push_back(VirtualGeometryBuilder::float_to_bits(bend));
		}
	}
};

void make_skin_list(const Mesh &p_mesh, const LocalVector<uint32_t> &p_indices, SkinList &r_list) {
	HashSet<uint32_t> bones;
	HashMap<uint32_t, float> pairs;
	LocalVector<uint32_t> corners;
	for (uint32_t t = 0; t < p_indices.size(); t += 3) {
		triangle_bones(*p_mesh.skinning, &p_indices[t], corners);
		for (uint32_t i = 0; i < corners.size(); i++) {
			bones.insert(corners[i]);
			for (uint32_t j = i + 1; j < corners.size(); j++) {
				pairs[p_mesh.pair_ids[pair_key(corners[i], corners[j])]] = 0.0f; // Source triangles cut no corners.
			}
		}
	}
	if (bones.is_empty()) {
		bones.insert(0); // No vertex has any weight. Every cluster needs a bone.
	}
	for (uint32_t bone : bones) {
		r_list.bones.push_back(bone);
	}
	r_list.sort_unique();
	r_list.add_pairs(pairs);
}

// Bones that share a large triangle, but none of the source, become a pair that only bends.
uint32_t get_pair_id(uint64_t p_key, Mesh &r_mesh, LocalVector<VirtualGeometryBuilder::BonePair> &r_pairs) {
	const HashMap<uint64_t, uint32_t>::Iterator it = r_mesh.pair_ids.find(p_key);
	if (it) {
		return it->value;
	}
	VirtualGeometryBuilder::BonePair pair;
	pair.bones[0] = int32_t(p_key >> 32);
	pair.bones[1] = int32_t(p_key & UINT32_MAX);
	r_pairs.push_back(pair);
	r_mesh.pair_ids.insert(p_key, r_pairs.size() - 1);
	return r_pairs.size() - 1;
}

struct PendingCluster {
	LocalVector<uint32_t> indices; // Global vertex indices.
	VirtualGeometryBuilder::Sphere self;
	uint32_t level = 0;
	int32_t output_index = -1; // Into Result::clusters once written.
};

struct LocalGeometry {
	LocalVector<uint32_t> global_of_local;
	LocalVector<float> positions;
	LocalVector<float> attributes;
	LocalVector<uint8_t> lock;
	LocalVector<uint32_t> indices; // Local.
};

// Copies the vertices referenced by p_indices into a compact local buffer, so
// meshoptimizer's per-vertex work scales with the group, not the whole mesh.
void make_local(const Mesh &p_mesh, const uint32_t *p_indices, uint32_t p_index_count, const uint8_t *p_position_locked, HashMap<uint32_t, uint32_t> &r_map, LocalGeometry &r_local) {
	r_map.clear();
	r_local.global_of_local.clear();
	r_local.positions.clear();
	r_local.attributes.clear();
	r_local.lock.clear();
	r_local.indices.resize(p_index_count);
	for (uint32_t i = 0; i < p_index_count; i++) {
		const uint32_t g = p_indices[i];
		HashMap<uint32_t, uint32_t>::Iterator it = r_map.find(g);
		uint32_t l;
		if (it) {
			l = it->value;
		} else {
			l = r_local.global_of_local.size();
			r_map.insert(g, l);
			r_local.global_of_local.push_back(g);
			for (int k = 0; k < 3; k++) {
				r_local.positions.push_back(p_mesh.positions[g * 3 + k]);
			}
			if (p_mesh.attributes) {
				for (uint32_t k = 0; k < ATTRIBUTE_COUNT; k++) {
					r_local.attributes.push_back(p_mesh.attributes[g * ATTRIBUTE_COUNT + k]);
				}
			}
			r_local.lock.push_back(p_position_locked ? p_position_locked[p_mesh.position_remap[g]] : 0);
		}
		r_local.indices[i] = l;
	}
}

// Splits local triangles into clusters; writes global indices.
void clusterize(const LocalGeometry &p_local, const VirtualGeometryBuilder::Settings &p_settings, LocalVector<LocalVector<uint32_t>> &r_clusters) {
	r_clusters.clear();
	const size_t index_count = p_local.indices.size();
	if (index_count == 0) {
		return;
	}
	const size_t vertex_count = p_local.global_of_local.size();
	LocalVector<meshopt_Meshlet> meshlets;
	meshlets.resize(meshopt_buildMeshletsBound(index_count, p_settings.max_vertices, p_settings.min_triangles));
	LocalVector<unsigned int> meshlet_vertices;
	meshlet_vertices.resize(index_count);
	LocalVector<unsigned char> meshlet_triangles;
	meshlet_triangles.resize(index_count);
	const size_t count = meshopt_buildMeshletsSpatial(meshlets.ptr(), meshlet_vertices.ptr(), meshlet_triangles.ptr(), p_local.indices.ptr(), index_count, p_local.positions.ptr(), vertex_count, sizeof(float) * 3, p_settings.max_vertices, p_settings.min_triangles, p_settings.max_triangles, 0.5f);
	r_clusters.resize(count);
	for (size_t m = 0; m < count; m++) {
		const meshopt_Meshlet &ml = meshlets[m];
		meshopt_optimizeMeshlet(&meshlet_vertices[ml.vertex_offset], &meshlet_triangles[ml.triangle_offset], ml.triangle_count, ml.vertex_count);
		LocalVector<uint32_t> &out = r_clusters[m];
		out.resize(ml.triangle_count * 3);
		for (uint32_t t = 0; t < ml.triangle_count * 3; t++) {
			out[t] = p_local.global_of_local[meshlet_vertices[ml.vertex_offset + meshlet_triangles[ml.triangle_offset + t]]];
		}
	}
}

void cull_bounds(const Mesh &p_mesh, const LocalVector<uint32_t> &p_indices, VirtualGeometryBuilder::Cluster &r_cluster) {
	// meshopt_computeClusterBounds wants a vertex count covering every index;
	// remap to a compact set first.
	HashMap<uint32_t, uint32_t> map;
	LocalVector<float> positions;
	LocalVector<uint32_t> local;
	local.resize(p_indices.size());
	for (uint32_t i = 0; i < p_indices.size(); i++) {
		HashMap<uint32_t, uint32_t>::Iterator it = map.find(p_indices[i]);
		if (it) {
			local[i] = it->value;
		} else {
			const uint32_t l = positions.size() / 3;
			map.insert(p_indices[i], l);
			for (int k = 0; k < 3; k++) {
				positions.push_back(p_mesh.positions[p_indices[i] * 3 + k]);
			}
			local[i] = l;
		}
	}
	const meshopt_Bounds b = meshopt_computeClusterBounds(local.ptr(), local.size(), positions.ptr(), positions.size() / 3, sizeof(float) * 3);
	r_cluster.cull_center = Vector3(b.center[0], b.center[1], b.center[2]);
	r_cluster.cull_radius = b.radius;
	r_cluster.cone_axis = Vector3(b.cone_axis[0], b.cone_axis[1], b.cone_axis[2]);
	r_cluster.cone_cutoff = b.cone_cutoff;
}

struct LevelJob {
	const Mesh *mesh = nullptr;
	const VirtualGeometryBuilder::Settings *settings = nullptr;
	const LocalVector<PendingCluster> *pending = nullptr;
	const LocalVector<LocalVector<uint32_t>> *groups = nullptr; // Pending cluster ids per group.
	const uint8_t *position_locked = nullptr;
	const LocalVector<uint32_t> *skin_lists = nullptr;
	uint32_t level = 0;
	uint32_t vertex_count = 0; // Before this level. Each group counts its moved vertices on from here.

	// Per group output.
	LocalVector<LocalVector<VirtualGeometryBuilder::MovedVertex>> moved;
	LocalVector<SkinList> group_skin; // Without the pairs: large triangles can add new ones.
	LocalVector<HashMap<uint64_t, float>> group_bends; // Of the new triangles, by pair_key().
	LocalVector<bool> simplified;
	LocalVector<VirtualGeometryBuilder::Sphere> group_sphere;
	LocalVector<LocalVector<LocalVector<uint32_t>>> new_clusters;

	// Appends the bone weights, in mesh units, to the attributes the simplifier sees.
	// Bones that have to share a channel are far apart in the list of bones, and so
	// hardly ever on the mesh.
	uint32_t add_bone_channels(const LocalVector<uint32_t> &p_bones, LocalGeometry &r_local) const {
		const uint32_t base = mesh->attributes ? ATTRIBUTE_COUNT : 0;
		const uint32_t channels = MIN(p_bones.size(), MAX_BONE_CHANNELS);
		const uint32_t stride = base + channels;
		LocalVector<float> attributes;
		attributes.resize_initialized(r_local.global_of_local.size() * stride);
		for (uint32_t v = 0; v < r_local.global_of_local.size(); v++) {
			float *to = &attributes[v * stride];
			for (uint32_t k = 0; k < base; k++) {
				to[k] = r_local.attributes[v * base + k];
			}
			const VirtualGeometryBuilder::Skinning &skinning = *mesh->skinning;
			for (uint32_t i = 0; i < skinning.influences; i++) {
				const uint32_t at = r_local.global_of_local[v] * skinning.influences + i;
				if (skinning.weights[at] > 0.0f) {
					const uint32_t bone = skinning.bones[at];
					const uint32_t rank = p_bones.span().bisect(bone, true);
					to[base + rank % channels] += skinning.weights[at] * mesh->bone_reach[bone];
				}
			}
		}
		r_local.attributes = attributes;
		return channels;
	}

	void run(uint32_t p_group) {
		const LocalVector<uint32_t> &members = (*groups)[p_group];
		LocalVector<uint32_t> merged;
		for (uint32_t id : members) {
			const LocalVector<uint32_t> &ci = (*pending)[id].indices;
			for (uint32_t idx : ci) {
				merged.push_back(idx);
			}
		}

		HashMap<uint32_t, uint32_t> map;
		LocalGeometry local;
		make_local(*mesh, merged.ptr(), merged.size(), position_locked, map, local);

		const size_t target = (merged.size() / 3 / 2) * 3;
		LocalVector<uint32_t> out;
		out.resize(merged.size());
		float result_error = 0.0f;
		const unsigned int options = meshopt_SimplifySparse | meshopt_SimplifyErrorAbsolute;
		float weights[MAX_ATTRIBUTES] = { settings->normal_weight, settings->normal_weight, settings->normal_weight, settings->uv_weight, settings->uv_weight };
		uint32_t attribute_count = mesh->attributes ? ATTRIBUTE_COUNT : 0;
		if (mesh->skinning) {
			SkinList &skin = group_skin[p_group];
			for (uint32_t id : members) {
				const VirtualGeometryBuilder::Sphere &s = (*pending)[id].self;
				for (uint32_t i = 0; i < s.bone_count; i++) {
					skin.bones.push_back((*skin_lists)[s.skin_offset + i]);
				}
			}
			skin.sort_unique();
			if (skin.bones.size() > 1) {
				const uint32_t channels = add_bone_channels(skin.bones, local);
				// The simplifier measures in units of the group's largest side.
				AABB bounds(Vector3(local.positions[0], local.positions[1], local.positions[2]), Vector3());
				for (uint32_t i = 3; i < local.positions.size(); i += 3) {
					bounds.expand_to(Vector3(local.positions[i], local.positions[i + 1], local.positions[i + 2]));
				}
				const float extent = bounds.get_longest_axis_size();
				for (uint32_t i = 0; i < channels; i++) {
					weights[attribute_count + i] = extent > 0.0f ? 1.0f / extent : 0.0f;
				}
				attribute_count += channels;
			}
		}
		size_t out_count;
		if (attribute_count > 0) {
			out_count = meshopt_simplifyWithAttributes(out.ptr(), local.indices.ptr(), local.indices.size(), local.positions.ptr(), local.global_of_local.size(), sizeof(float) * 3, local.attributes.ptr(), sizeof(float) * attribute_count, weights, attribute_count, local.lock.ptr(), target, FLT_MAX, options, &result_error);
		} else {
			out_count = meshopt_simplifyWithAttributes(out.ptr(), local.indices.ptr(), local.indices.size(), local.positions.ptr(), local.global_of_local.size(), sizeof(float) * 3, nullptr, 0, nullptr, 0, local.lock.ptr(), target, FLT_MAX, options, &result_error);
		}

		if (out_count == 0 || float(out_count) > float(merged.size()) * (1.0f - settings->min_reduction)) {
			simplified[p_group] = false;
			return;
		}
		simplified[p_group] = true;

		// Group sphere contains every child's LOD sphere, and its error is at
		// least every child's: both stay monotonic up the DAG.
		LocalVector<float> spheres;
		float max_child_error = 0.0f;
		for (uint32_t id : members) {
			const VirtualGeometryBuilder::Sphere &s = (*pending)[id].self;
			spheres.push_back(s.center.x);
			spheres.push_back(s.center.y);
			spheres.push_back(s.center.z);
			spheres.push_back(s.radius);
			max_child_error = MAX(max_child_error, s.error);
		}
		const meshopt_Bounds b = meshopt_computeSphereBounds(spheres.ptr(), members.size(), sizeof(float) * 4, spheres.ptr() + 3, sizeof(float) * 4);
		VirtualGeometryBuilder::Sphere gs;
		gs.center = Vector3(b.center[0], b.center[1], b.center[2]);
		gs.radius = b.radius;
		gs.error = max_child_error + result_error;
		if (mesh->skinning && group_skin[p_group].bones.size() > 1) {
			for (size_t i = 0; i < out_count; i += 3) {
				const uint32_t triangle[3] = { local.global_of_local[out[i]], local.global_of_local[out[i + 1]], local.global_of_local[out[i + 2]] };
				add_bends(*mesh, triangle, group_bends[p_group]);
			}
		}
		group_sphere[p_group] = gs;

		out.resize(out_count);
		SWAP(local.indices, out);
		if (settings->preserve_area && !mesh->skinning) {
			// Not part of the error: like the simplification itself, it is what keeps the look.
			group_sphere[p_group].radius += preserve_area(out, local, moved[p_group]);
		}
		clusterize(local, *settings, new_clusters[p_group]);
	}

	// Simplification takes loose parts like leaves apart, or away altogether, and a crown
	// gets thin. Grows the parts that are left until they are as large as all were before.
	// Closed parts, parts that reach beyond the group and large ones stay as they are.
	// Returns how far any vertex moved at most.
	float preserve_area(const LocalVector<uint32_t> &p_before, LocalGeometry &r_local, LocalVector<VirtualGeometryBuilder::MovedVertex> &r_moved) const {
		// Per level. Only slivers of a part, or groups with hardly any part left, need more:
		// better too thin than a few huge leaves.
		constexpr float MAX_GROWTH = 2.0f;
		constexpr float MIN_GROWTH = 1.005f; // Less isn't worth new vertices.
		constexpr float MAX_SHARE = 1.0f / 16.0f; // Of the mesh, for a part to be a loose one.

		const uint32_t count = r_local.global_of_local.size();
		// Parts are found by position, so seams don't split them.
		LocalVector<uint32_t> same;
		LocalVector<uint32_t> joined;
		same.resize(count);
		joined.resize(count);
		HashMap<uint32_t, uint32_t> first;
		for (uint32_t v = 0; v < count; v++) {
			const uint32_t position = mesh->position_remap[r_local.global_of_local[v]];
			const HashMap<uint32_t, uint32_t>::Iterator it = first.find(position);
			same[v] = it ? it->value : v;
			joined[v] = v;
			if (!it) {
				first.insert(position, v);
			}
		}
		auto part_of = [&](uint32_t p_vertex) {
			uint32_t v = same[p_vertex];
			while (joined[v] != v) {
				joined[v] = joined[joined[v]];
				v = joined[v];
			}
			return v;
		};
		HashMap<uint64_t, uint32_t> edges;
		for (uint32_t t = 0; t < p_before.size(); t += 3) {
			for (int k = 0; k < 3; k++) {
				const uint32_t a = same[p_before[t + k]];
				const uint32_t b = same[p_before[t + (k + 1) % 3]];
				joined[part_of(a)] = part_of(b);
				edges[pair_key(a, b)]++;
			}
		}

		struct Part {
			bool open = false;
			bool fixed = false;
			float area[2] = {}; // Before and after.
			Vector3 center[2];
			float radius[2] = {};
			float limit = 1.0f; // Of the growth.
			float growth = 1.0f;
		};
		LocalVector<Part> parts; // By their first vertex.
		parts.resize(count);
		for (const KeyValue<uint64_t, uint32_t> &edge : edges) {
			const uint32_t a = uint32_t(edge.key);
			const uint32_t b = uint32_t(edge.key >> 32);
			// The border of the group is locked: the part may go on there.
			if (edge.value == 1 && !(r_local.lock[a] && r_local.lock[b])) {
				parts[part_of(a)].open = true;
			}
		}
		for (uint32_t v = 0; v < count; v++) {
			if (r_local.lock[v]) {
				parts[part_of(v)].fixed = true;
			}
		}
		auto position_of = [&](uint32_t p_vertex) {
			const float *p = &r_local.positions[p_vertex * 3];
			return Vector3(p[0], p[1], p[2]);
		};
		for (int i = 0; i < 2; i++) {
			const LocalVector<uint32_t> &indices = i == 0 ? p_before : r_local.indices;
			for (uint32_t t = 0; t < indices.size(); t += 3) {
				const Vector3 a = position_of(indices[t]);
				const Vector3 b = position_of(indices[t + 1]);
				const Vector3 c = position_of(indices[t + 2]);
				const float area = (b - a).cross(c - a).length() * 0.5f;
				Part &part = parts[part_of(indices[t])];
				part.area[i] += area;
				part.center[i] += (a + b + c) * (area / 3.0f);
			}
			for (Part &part : parts) {
				if (part.area[i] > 0.0f) {
					part.center[i] /= part.area[i];
				}
			}
			for (uint32_t index : indices) {
				Part &part = parts[part_of(index)];
				part.radius[i] = MAX(part.radius[i], float(part.center[i].distance_to(position_of(index))));
			}
		}

		// First each part makes up for its own loss, then all for the parts that are gone.
		float wanted = 0.0f;
		float grown = 0.0f;
		for (Part &part : parts) {
			if (!part.open || part.area[0] > mesh->area * MAX_SHARE) {
				part.fixed = true;
				continue;
			}
			wanted += part.area[0];
			if (part.fixed) {
				wanted -= part.area[1];
			} else if (part.area[1] > 0.0f) {
				// What is left can be long and thin. Don't make a spike of it.
				part.limit = CLAMP(MAX_GROWTH * part.radius[0] / part.radius[1], 1.0f, MAX_GROWTH);
				part.growth = CLAMP(Math::sqrt(part.area[0] / part.area[1]), 1.0f, part.limit);
				grown += part.area[1] * part.growth * part.growth;
			}
		}
		if (grown <= 0.0f) {
			return 0.0f;
		}
		const float growth = wanted > grown ? MIN(Math::sqrt(wanted / grown), MAX_GROWTH) : 1.0f;

		LocalVector<bool> done;
		done.resize_initialized(count);
		float farthest = 0.0f;
		for (uint32_t index : r_local.indices) {
			const Part &part = parts[part_of(index)];
			const float factor = MIN(part.growth * growth, part.limit);
			if (done[index] || part.fixed || part.area[1] <= 0.0f || factor < MIN_GROWTH) {
				continue;
			}
			done[index] = true;
			const Vector3 from = position_of(index);
			const Vector3 to = part.center[0] + (from - part.center[1]) * factor;
			farthest = MAX(farthest, float(from.distance_to(to)));
			r_moved.push_back({ r_local.global_of_local[index], to });
			r_local.global_of_local[index] = vertex_count + r_moved.size() - 1;
			for (int k = 0; k < 3; k++) {
				r_local.positions[index * 3 + k] = to[k];
			}
		}
		return farthest;
	}

	static void run_task(void *p_userdata, uint32_t p_index) {
		static_cast<LevelJob *>(p_userdata)->run(p_index);
	}
};

} // namespace

bool VirtualGeometryBuilder::build(const Vector3 *p_positions, uint32_t p_vertex_count, const Vector3 *p_normals, const Vector2 *p_uvs, const uint32_t *p_indices, uint32_t p_index_count, const Settings &p_settings, Result &r_result, const uint8_t *p_locked, const Skinning *p_skinning) {
	r_result = Result();
	ERR_FAIL_NULL_V(p_positions, false);
	ERR_FAIL_NULL_V(p_indices, false);
	ERR_FAIL_COND_V_MSG(p_index_count == 0 || p_index_count % 3 != 0, false, "Index count must be a non-zero multiple of 3.");
	ERR_FAIL_COND_V(p_settings.max_triangles == 0 || p_settings.max_triangles > 512, false);
	ERR_FAIL_COND_V(p_settings.min_triangles == 0 || p_settings.min_triangles > p_settings.max_triangles, false);
	ERR_FAIL_COND_V(p_settings.max_vertices < 3 || p_settings.max_vertices > 256, false);
	ERR_FAIL_COND_V(p_settings.group_size < 2, false);
	for (uint32_t i = 0; i < p_index_count; i++) {
		ERR_FAIL_COND_V_MSG(p_indices[i] >= p_vertex_count, false, "Index out of range.");
	}

	// Float copies: meshoptimizer is float-only and real_t may be double.
	LocalVector<float> positions;
	positions.resize(p_vertex_count * 3);
	for (uint32_t v = 0; v < p_vertex_count; v++) {
		positions[v * 3 + 0] = p_positions[v].x;
		positions[v * 3 + 1] = p_positions[v].y;
		positions[v * 3 + 2] = p_positions[v].z;
	}
	LocalVector<float> attributes;
	if (p_normals || p_uvs) {
		attributes.resize(p_vertex_count * ATTRIBUTE_COUNT);
		for (uint32_t v = 0; v < p_vertex_count; v++) {
			float *a = &attributes[v * ATTRIBUTE_COUNT];
			const Vector3 n = p_normals ? p_normals[v] : Vector3();
			const Vector2 uv = p_uvs ? p_uvs[v] : Vector2();
			a[0] = n.x;
			a[1] = n.y;
			a[2] = n.z;
			a[3] = uv.x;
			a[4] = uv.y;
		}
	}
	LocalVector<uint32_t> position_remap;
	position_remap.resize(p_vertex_count);
	meshopt_generatePositionRemap(position_remap.ptr(), positions.ptr(), p_vertex_count, sizeof(float) * 3);

	Mesh mesh;
	mesh.positions = positions.ptr();
	mesh.attributes = attributes.is_empty() ? nullptr : attributes.ptr();
	mesh.vertex_count = p_vertex_count;
	mesh.position_remap = position_remap.ptr();
	for (uint32_t t = 0; t < p_index_count && p_settings.preserve_area; t += 3) {
		const Vector3 &a = p_positions[p_indices[t]];
		mesh.area += (p_positions[p_indices[t + 1]] - a).cross(p_positions[p_indices[t + 2]] - a).length() * 0.5f;
	}

	r_result.source_triangles = p_index_count / 3;

	if (p_skinning) {
		ERR_FAIL_COND_V(p_skinning->bones == nullptr || p_skinning->weights == nullptr || p_skinning->influences == 0, false);
		int32_t largest = 0;
		for (uint32_t i = 0; i < p_vertex_count * p_skinning->influences; i++) {
			// Bone indices are 16-bit in the vertex buffer.
			ERR_FAIL_COND_V_MSG(p_skinning->weights[i] > 0.0f && (p_skinning->bones[i] < 0 || p_skinning->bones[i] > UINT16_MAX), false, "Bone out of range.");
			largest = p_skinning->weights[i] > 0.0f ? MAX(largest, p_skinning->bones[i]) : largest;
		}
		mesh.skinning = p_skinning;
		find_bone_pairs(p_indices, p_index_count, largest + 1, mesh, r_result.bone_pairs);
	}

	// Writes a pending cluster to the result with its parent still open.
	auto emit = [&](PendingCluster &p_cluster) {
		Cluster c;
		c.index_offset = r_result.indices.size();
		c.index_count = p_cluster.indices.size();
		c.level = p_cluster.level;
		c.self = p_cluster.self;
		c.parent = p_cluster.self;
		c.parent.error = FLT_MAX;
		cull_bounds(mesh, p_cluster.indices, c);
		for (uint32_t idx : p_cluster.indices) {
			r_result.indices.push_back(idx);
		}
		p_cluster.output_index = r_result.clusters.size();
		r_result.clusters.push_back(c);
	};

	// Level 0: the source triangles, clustered.
	LocalVector<PendingCluster> pending;
	{
		HashMap<uint32_t, uint32_t> map;
		LocalGeometry local;
		make_local(mesh, p_indices, p_index_count, nullptr, map, local);
		LocalVector<LocalVector<uint32_t>> clusters;
		clusterize(local, p_settings, clusters);
		pending.resize(clusters.size());
		for (uint32_t i = 0; i < clusters.size(); i++) {
			PendingCluster &pc = pending[i];
			pc.indices = clusters[i];
			pc.level = 0;
			Cluster tmp;
			cull_bounds(mesh, pc.indices, tmp);
			pc.self.center = tmp.cull_center;
			pc.self.radius = tmp.cull_radius;
			pc.self.error = 0.0f;
			if (mesh.skinning) {
				SkinList skin;
				make_skin_list(mesh, pc.indices, skin);
				skin.store(r_result.skin_lists, pc.self);
			}
			emit(pc);
		}
	}

	// Positions on the border of a cluster that stopped simplifying stay
	// locked for good: that cluster is drawn at every distance beyond here.
	LocalVector<uint8_t> retired_lock;
	retired_lock.resize_initialized(p_vertex_count);
	if (p_locked) {
		for (uint32_t v = 0; v < p_vertex_count; v++) {
			retired_lock[position_remap[v]] |= p_locked[v];
		}
	}
	LocalVector<int32_t> group_of_position;
	group_of_position.resize(p_vertex_count);
	LocalVector<uint8_t> position_locked;
	position_locked.resize(p_vertex_count);

	uint32_t level = 1;
	while (pending.size() > 1) {
		// Partition clusters into groups, using position ids so clusters that
		// meet across a UV seam still count as neighbours.
		LocalVector<uint32_t> all_indices;
		LocalVector<uint32_t> counts;
		for (const PendingCluster &pc : pending) {
			for (uint32_t idx : pc.indices) {
				all_indices.push_back(position_remap[idx]);
			}
			counts.push_back(pc.indices.size());
		}
		LocalVector<uint32_t> partition;
		partition.resize(pending.size());
		const size_t group_count = meshopt_partitionClusters(partition.ptr(), all_indices.ptr(), all_indices.size(), counts.ptr(), pending.size(), positions.ptr(), position_remap.size(), sizeof(float) * 3, p_settings.group_size);
		LocalVector<LocalVector<uint32_t>> groups;
		groups.resize(group_count);
		for (uint32_t i = 0; i < pending.size(); i++) {
			groups[partition[i]].push_back(i);
		}

		// Lock every position shared by two groups (and every position of a
		// retired cluster), so each group's outer border survives simplification.
		for (uint32_t v = 0; v < position_remap.size(); v++) {
			group_of_position[v] = -1;
			position_locked[v] = retired_lock[v];
		}
		for (uint32_t i = 0; i < pending.size(); i++) {
			const int32_t g = partition[i];
			for (uint32_t idx : pending[i].indices) {
				const uint32_t p = position_remap[idx];
				if (group_of_position[p] == -1) {
					group_of_position[p] = g;
				} else if (group_of_position[p] != g) {
					position_locked[p] = 1;
				}
			}
		}

		LevelJob job;
		job.mesh = &mesh;
		job.settings = &p_settings;
		job.pending = &pending;
		job.groups = &groups;
		job.position_locked = position_locked.ptr();
		job.skin_lists = &r_result.skin_lists;
		job.level = level;
		job.vertex_count = position_remap.size();
		job.moved.resize(group_count);
		job.group_skin.resize(group_count);
		job.group_bends.resize(group_count);
		job.simplified.resize(group_count);
		job.group_sphere.resize(group_count);
		job.new_clusters.resize(group_count);
		WorkerThreadPool *pool = WorkerThreadPool::get_singleton();
		if (pool && group_count > 1) {
			const WorkerThreadPool::GroupID gid = pool->add_native_group_task(&LevelJob::run_task, &job, group_count, -1, true, "VirtualGeometryBuilder");
			pool->wait_for_group_task_completion(gid);
		} else {
			for (uint32_t g = 0; g < group_count; g++) {
				job.run(g);
			}
		}

		LocalVector<PendingCluster> next;
		for (uint32_t g = 0; g < group_count; g++) {
			if (!job.simplified[g]) {
				// Retire: these clusters stay roots.
				for (uint32_t id : groups[g]) {
					for (uint32_t idx : pending[id].indices) {
						retired_lock[position_remap[idx]] = 1;
					}
				}
				continue;
			}
			// The moved vertices of this group come after those of the groups before it.
			const uint32_t moved_offset = position_remap.size() - job.vertex_count;
			HashMap<uint32_t, uint32_t> moved_position;
			for (MovedVertex vertex : job.moved[g]) {
				const uint32_t index = position_remap.size();
				const uint32_t position = position_remap[vertex.source];
				if (!moved_position.has(position)) {
					moved_position.insert(position, index);
				}
				position_remap.push_back(moved_position[position]);
				for (int k = 0; k < 3; k++) {
					positions.push_back(vertex.position[k]);
				}
				if (!attributes.is_empty()) {
					for (uint32_t k = 0; k < ATTRIBUTE_COUNT; k++) {
						const float value = attributes[vertex.source * ATTRIBUTE_COUNT + k];
						attributes.push_back(value);
					}
				}
				if (vertex.source >= p_vertex_count) {
					vertex.source = r_result.moved_vertices[vertex.source - p_vertex_count].source;
				}
				r_result.moved_vertices.push_back(vertex);
			}
			mesh.positions = positions.ptr(); // Adding to them can move them.
			mesh.attributes = attributes.is_empty() ? nullptr : attributes.ptr();
			mesh.position_remap = position_remap.ptr();
			mesh.vertex_count = position_remap.size();
			Sphere &gs = job.group_sphere[g];
			if (mesh.skinning) {
				// The bends of the clusters it replaces too, so they grow up the DAG like the error.
				HashMap<uint32_t, float> bends;
				for (uint32_t id : groups[g]) {
					const Sphere &s = pending[id].self;
					const uint32_t *list = r_result.skin_lists.ptr() + s.skin_offset + s.bone_count;
					for (uint32_t i = 0; i < s.pair_count; i++) {
						float &largest = bends[list[i]];
						largest = MAX(largest, bits_to_float(list[s.pair_count + i]));
					}
				}
				for (const KeyValue<uint64_t, float> &E : job.group_bends[g]) {
					float &largest = bends[get_pair_id(E.key, mesh, r_result.bone_pairs)];
					largest = MAX(largest, E.value);
				}
				job.group_skin[g].add_pairs(bends);
				job.group_skin[g].store(r_result.skin_lists, gs);
			}
			for (uint32_t id : groups[g]) {
				r_result.clusters[pending[id].output_index].parent = gs;
			}
			for (LocalVector<uint32_t> &ci : job.new_clusters[g]) {
				PendingCluster pc;
				pc.indices = ci;
				for (uint32_t &index : pc.indices) {
					index += index >= job.vertex_count ? moved_offset : 0;
				}
				pc.level = level;
				pc.self = gs;
				emit(pc);
				next.push_back(pc);
			}
		}
		if (next.is_empty()) {
			break;
		}
		pending = next;
		retired_lock.resize_initialized(position_remap.size());
		group_of_position.resize(position_remap.size());
		position_locked.resize(position_remap.size());
		level++;
	}

	r_result.level_count = level;
	for (const Cluster &c : r_result.clusters) {
		if (c.parent.error == FLT_MAX) {
			r_result.root_triangles += c.index_count / 3;
		}
	}
	return true;
}
