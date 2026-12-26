/**************************************************************************/
/*  virtual_geometry_pages.cpp                                            */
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

#include "virtual_geometry_pages.h"

#include "virtual_geometry_culler.h"
#include "virtual_mesh.h"

#include "core/io/compression.h"
#include "core/io/file_access.h"
#include "core/math/aabb.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"
#include "scene/resources/mesh.h"
#include "servers/rendering/rendering_server.h"

#include <meshoptimizer.h>

#include <cfloat>

namespace {

// The LOD sphere and error of a group: equal for all clusters in it, and for all
// clusters made from it.
struct GroupKey {
	float values[5];

	explicit GroupKey(const float *p_values) {
		memcpy(values, p_values, sizeof(values));
	}
	bool operator==(const GroupKey &p_other) const { return memcmp(values, p_other.values, sizeof(values)) == 0; }
	uint32_t hash() const { return hash_murmur3_buffer(values, sizeof(values)); }
};

struct Group {
	LocalVector<uint32_t> clusters;
	Vector3 center;
	uint32_t level = 0;
	uint32_t order = 0; // Along a curve through space.
	uint32_t vertex_count = 0;
	uint32_t index_count = 0;
	uint32_t page = UINT32_MAX;
	bool root = false;

	bool operator<(const Group &p_other) const {
		if (root != p_other.root) {
			return root;
		}
		return level != p_other.level ? level > p_other.level : order < p_other.order;
	}
};

uint32_t spread_bits(uint32_t p_value) {
	uint32_t v = p_value & 0x3FF;
	v = (v | (v << 16)) & 0x030000FF;
	v = (v | (v << 8)) & 0x0300F00F;
	v = (v | (v << 4)) & 0x030C30C3;
	return (v | (v << 2)) & 0x09249249;
}

uint32_t morton_order(const Vector3 &p_position, const AABB &p_bounds) {
	uint32_t order = 0;
	for (int i = 0; i < 3; i++) {
		const real_t size = MAX(p_bounds.size[i], real_t(1e-20));
		order |= spread_bits(uint32_t(CLAMP((p_position[i] - p_bounds.position[i]) / size, real_t(0.0), real_t(1.0)) * 1023)) << i;
	}
	return order;
}

// Puts groups into pages. Every vertex is stored once per page and most of them
// belong to one or two groups, so what a page has room for depends on which
// groups are in it.
struct PagePacker {
	static constexpr uint32_t WINDOW = 64; // How many groups to look at that share nothing with the page.
	static constexpr uint32_t MAX_NEIGHBOURS = 256; // How many that do. More only if many share the same vertex.
	static constexpr float DISTANCE_WEIGHT = 2.0f;
	static constexpr float GAP_WEIGHT = 0.5f;

	LocalVector<Group> &groups;
	const LocalVector<uint32_t> &vertices; // Of the groups, one after the other.
	const LocalVector<uint32_t> &vertices_offset;
	uint32_t page_vertices = 0;
	uint32_t page_indices = 0;
	float size = 1.0f; // Of the mesh.
	uint32_t page_count = 0;
	LocalVector<uint32_t> order; // The groups by page.

private:
	static constexpr uint32_t NONE = UINT32_MAX;

	LocalVector<uint32_t> last_page; // Of each vertex.
	LocalVector<uint32_t> last_use; // Of each vertex, into vertices.
	LocalVector<uint32_t> previous_use; // Of the same vertex.
	LocalVector<uint32_t> user; // Of each use: the group.
	LocalVector<uint32_t> shared; // Vertices of each group that the page has already.
	LocalVector<uint32_t> next; // Group that is in no page yet, one further on for each.
	LocalVector<uint32_t> previous;

public:
	PagePacker(LocalVector<Group> &r_groups, const LocalVector<uint32_t> &p_vertices, const LocalVector<uint32_t> &p_vertices_offset, uint32_t p_vertex_count) :
			groups(r_groups), vertices(p_vertices), vertices_offset(p_vertices_offset) {
		last_page.resize(p_vertex_count);
		last_use.resize(p_vertex_count);
		for (uint32_t v = 0; v < p_vertex_count; v++) {
			last_page[v] = NONE;
			last_use[v] = NONE;
		}
		previous_use.resize(vertices.size());
		user.resize(vertices.size());
		shared.resize_initialized(groups.size());
		next.resize(groups.size() + 1);
		previous.resize(groups.size() + 1);
	}

	// Starts new pages for the groups from p_from to p_to - 1, which are sorted along a curve.
	void pack(uint32_t p_from, uint32_t p_to) {
		const uint32_t first_use = vertices_offset[p_from];
		for (uint32_t g = p_from; g < p_to; g++) {
			for (uint32_t i = vertices_offset[g]; i < vertices_offset[g + 1]; i++) {
				const uint32_t last = last_use[vertices[i]];
				previous_use[i] = last != NONE && last >= first_use ? last : NONE;
				last_use[vertices[i]] = i;
				user[i] = g;
			}
			next[g] = g + 1;
			previous[g] = g > p_from ? g - 1 : NONE;
		}
		const float average_vertices = float(vertices.size()) / groups.size();
		uint32_t first = p_from;
		LocalVector<uint32_t> neighbours;
		while (first < p_to) {
			const uint32_t page = page_count++;
			uint32_t used_vertices = 0;
			uint32_t used_indices = 0;
			uint32_t used_groups = 0;
			Vector3 center;
			neighbours.clear();
			uint32_t best = first;
			while (best != NONE) {
				Group &added = groups[best];
				added.page = page;
				order.push_back(best);
				if (previous[best] == NONE) {
					first = next[best];
				} else {
					next[previous[best]] = next[best];
				}
				if (next[best] < p_to) {
					previous[next[best]] = previous[best];
				}
				used_vertices += added.vertex_count - shared[best];
				used_indices += added.index_count;
				center = (center * used_groups + added.center) / (used_groups + 1);
				used_groups++;
				for (uint32_t i = vertices_offset[best]; i < vertices_offset[best + 1]; i++) {
					const uint32_t v = vertices[i];
					if (last_page[v] == page) {
						continue;
					}
					last_page[v] = page;
					for (uint32_t use = last_use[v]; use != NONE; use = previous_use[use]) {
						const uint32_t g = user[use];
						if (groups[g].page == NONE && shared[g]++ == 0) {
							neighbours.push_back(g);
						}
					}
				}

				best = NONE;
				float best_score = 0.0f;
				auto consider = [&](uint32_t p_group) {
					const Group &group = groups[p_group];
					const uint32_t vertices_after = used_vertices + group.vertex_count - shared[p_group];
					if (group.page != NONE || vertices_after > page_vertices || used_indices + group.index_count > page_indices) {
						return;
					}
					// Prefer what shares vertices and is close, and don't leave a gap that no group fits in.
					float score = float(shared[p_group]) / MAX(group.vertex_count, 1u) - DISTANCE_WEIGHT * float(group.center.distance_to(center)) / size;
					const float gap = page_vertices - vertices_after;
					if (gap < average_vertices) {
						score -= GAP_WEIGHT * gap / average_vertices;
					}
					if (best == NONE || score > best_score) {
						best = p_group;
						best_score = score;
					}
				};
				for (uint32_t i = 0; i < neighbours.size() && i < MAX_NEIGHBOURS;) {
					if (groups[neighbours[i]].page != NONE) {
						neighbours.remove_at_unordered(i);
					} else {
						consider(neighbours[i++]);
					}
				}
				uint32_t g = first;
				for (uint32_t i = 0; i < WINDOW && g < p_to; i++, g = next[g]) {
					consider(g);
				}
			}
			for (uint32_t g : neighbours) {
				shared[g] = 0;
			}
		}
	}
};

// Picks vertices by p_source, which may repeat them, from every vertex array.
Array gather_vertices(const Array &p_arrays, const LocalVector<uint32_t> &p_source, uint32_t p_vertex_count) {
	Array out;
	out.resize(Mesh::ARRAY_MAX);
	for (int a = 0; a < Mesh::ARRAY_MAX; a++) {
		const Variant &v = p_arrays[a];
		if (a == Mesh::ARRAY_INDEX) {
			continue;
		}
		switch (v.get_type()) {
#define VG_GATHER(m_enum, m_type) \
	case Variant::m_enum: { \
		const m_type from = v; \
		const uint32_t per = from.size() / p_vertex_count; \
		m_type to; \
		to.resize(p_source.size() * per); \
		auto *w = to.ptrw(); \
		for (uint32_t i = 0; i < p_source.size(); i++) { \
			for (uint32_t k = 0; k < per; k++) { \
				w[i * per + k] = from[p_source[i] * per + k]; \
			} \
		} \
		out[a] = to; \
	} break;
			VG_GATHER(PACKED_VECTOR3_ARRAY, PackedVector3Array)
			VG_GATHER(PACKED_VECTOR2_ARRAY, PackedVector2Array)
			VG_GATHER(PACKED_FLOAT32_ARRAY, PackedFloat32Array)
			VG_GATHER(PACKED_FLOAT64_ARRAY, PackedFloat64Array)
			VG_GATHER(PACKED_COLOR_ARRAY, PackedColorArray)
			VG_GATHER(PACKED_INT32_ARRAY, PackedInt32Array)
			VG_GATHER(PACKED_BYTE_ARRAY, PackedByteArray)
#undef VG_GATHER
			default:
				break;
		}
	}
	return out;
}

} // namespace

bool VirtualGeometryPages::build_layout(const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedInt32Array &p_indices, uint32_t p_vertex_count, uint32_t p_target_vertices) {
	const uint32_t cluster_count = p_ranges.size() / VirtualMesh::RANGE_STRIDE;
	const float *lod = p_lod.ptr();
	const int32_t *ranges = p_ranges.ptr();
	ERR_FAIL_COND_V(cluster_count == 0 || uint32_t(p_lod.size()) != cluster_count * VirtualMesh::LOD_STRIDE, false);

	// Clusters that share a parent form a group; each root is one by itself.
	LocalVector<Group> groups;
	HashMap<GroupKey, uint32_t> group_of;
	AABB bounds(Vector3(lod[0], lod[1], lod[2]), Vector3());
	for (uint32_t c = 0; c < cluster_count; c++) {
		const float *parent = lod + c * VirtualMesh::LOD_STRIDE + 5;
		const uint32_t level = ranges[c * VirtualMesh::RANGE_STRIDE + 2];
		const bool root = parent[4] >= FLT_MAX;
		const GroupKey key(parent);
		uint32_t g = groups.size();
		if (!root && group_of.has(key)) {
			g = group_of[key];
		} else {
			groups.push_back(Group());
			groups[g].root = root;
			groups[g].level = level;
			if (!root) {
				group_of.insert(key, g);
			}
			bounds.expand_to(Vector3(parent[0], parent[1], parent[2]));
		}
		if (groups[g].level != level) {
			return false;
		}
		groups[g].clusters.push_back(c);
	}

	LocalVector<uint32_t> last_user; // Of each vertex.
	last_user.resize(p_vertex_count);
	for (uint32_t &user : last_user) {
		user = UINT32_MAX;
	}
	uint32_t largest_vertices = p_target_vertices;
	uint64_t total_vertices = 0;
	uint64_t total_indices = 0;
	for (uint32_t g = 0; g < groups.size(); g++) {
		Group &group = groups[g];
		const float *parent = lod + group.clusters[0] * VirtualMesh::LOD_STRIDE + 5;
		group.center = Vector3(parent[0], parent[1], parent[2]);
		group.order = morton_order(group.center, bounds);
		for (uint32_t c : group.clusters) {
			const int32_t *range = ranges + c * VirtualMesh::RANGE_STRIDE;
			ERR_FAIL_COND_V(range[0] < 0 || range[1] < 0 || int64_t(range[0]) + range[1] > p_indices.size(), false);
			group.index_count += range[1];
			for (int32_t i = 0; i < range[1]; i++) {
				const uint32_t v = p_indices[range[0] + i];
				ERR_FAIL_COND_V(v >= p_vertex_count, false);
				if (last_user[v] != g) {
					last_user[v] = g;
					group.vertex_count++;
				}
			}
		}
		largest_vertices = MAX(largest_vertices, group.vertex_count);
		total_vertices += group.vertex_count;
		total_indices += group.index_count;
	}
	if (largest_vertices > 65536 || total_vertices == 0) {
		return false;
	}
	page_vertices = largest_vertices;
	// Room for as many indices as pages full of vertices need on average, and a bit more.
	page_indices = uint32_t(total_indices * page_vertices / total_vertices * 9 / 8);
	for (const Group &group : groups) {
		page_indices = MAX(page_indices, group.index_count);
	}
	page_indices = Math::division_round_up(page_indices, 6u) * 6; // Whole triangles, and two are stored in one integer.

	groups.sort();

	LocalVector<uint32_t> group_vertices;
	LocalVector<uint32_t> group_vertices_offset;
	group_vertices.reserve(total_vertices);
	for (uint32_t &user : last_user) {
		user = UINT32_MAX;
	}
	for (uint32_t g = 0; g < groups.size(); g++) {
		group_vertices_offset.push_back(group_vertices.size());
		for (uint32_t c : groups[g].clusters) {
			const int32_t *range = ranges + c * VirtualMesh::RANGE_STRIDE;
			for (int32_t i = 0; i < range[1]; i++) {
				const uint32_t v = p_indices[range[0] + i];
				if (last_user[v] != g) {
					last_user[v] = g;
					group_vertices.push_back(v);
				}
			}
		}
	}
	group_vertices_offset.push_back(group_vertices.size());

	// A page never mixes levels, except for the roots.
	PagePacker packer(groups, group_vertices, group_vertices_offset, p_vertex_count);
	packer.page_vertices = page_vertices;
	packer.page_indices = page_indices;
	packer.size = MAX(float(bounds.get_longest_axis_size()), 1e-20f);
	for (uint32_t from = 0; from < groups.size();) {
		uint32_t to = from + 1;
		while (to < groups.size() && groups[to].root == groups[from].root && (groups[to].root || groups[to].level == groups[from].level)) {
			to++;
		}
		packer.pack(from, to);
		if (groups[from].root) {
			root_page_count = packer.page_count;
		}
		from = to;
	}
	page_count = packer.page_count;

	cluster_pages.resize(cluster_count);
	cluster_ranges = p_ranges;
	int32_t *w_ranges = cluster_ranges.ptrw();
	indices.resize_initialized(size_t(page_count) * page_indices);
	source_vertices.resize_initialized(size_t(page_count) * page_vertices);
	LocalVector<uint32_t> local_of; // Vertex to its place in its last user.
	local_of.resize(p_vertex_count);
	for (uint32_t &user : last_user) {
		user = UINT32_MAX;
	}
	uint32_t used_vertices = 0;
	uint32_t used_indices = 0;
	uint32_t last_page = UINT32_MAX;
	for (uint32_t g : packer.order) {
		const Group &group = groups[g];
		if (group.page != last_page) {
			last_page = group.page;
			used_vertices = 0;
			used_indices = 0;
		}
		for (uint32_t c : group.clusters) {
			cluster_pages[c].page = group.page;
			int32_t *range = w_ranges + c * VirtualMesh::RANGE_STRIDE;
			const uint32_t from = range[0];
			range[0] = used_indices;
			for (int32_t i = 0; i < range[1]; i++) {
				const uint32_t v = p_indices[from + i];
				if (last_user[v] != group.page) {
					last_user[v] = group.page;
					local_of[v] = used_vertices;
					source_vertices[size_t(group.page) * page_vertices + used_vertices] = v;
					used_vertices++;
				}
				indices[size_t(group.page) * page_indices + used_indices] = uint16_t(local_of[v]);
				used_indices++;
			}
		}
	}

	// A cluster made from a group stands in for it while its page is missing.
	LocalVector<HashSet<uint32_t>> page_needs;
	page_needs.resize(page_count);
	for (uint32_t c = 0; c < cluster_count; c++) {
		if (ranges[c * VirtualMesh::RANGE_STRIDE + 2] == 0) {
			continue; // Source triangles.
		}
		const HashMap<GroupKey, uint32_t>::Iterator it = group_of.find(GroupKey(lod + c * VirtualMesh::LOD_STRIDE));
		if (!it) {
			return false;
		}
		cluster_pages[c].child_page = 0; // Set below: sorting moved the groups.
	}
	HashMap<GroupKey, uint32_t> page_of;
	for (const Group &group : groups) {
		if (!group.root) {
			page_of.insert(GroupKey(lod + group.clusters[0] * VirtualMesh::LOD_STRIDE + 5), group.page);
		}
	}
	for (uint32_t c = 0; c < cluster_count; c++) {
		ClusterPage &cp = cluster_pages[c];
		if (cp.child_page == NO_PAGE) {
			continue;
		}
		cp.child_page = page_of[GroupKey(lod + c * VirtualMesh::LOD_STRIDE)];
		if (cp.page >= cp.child_page) {
			return false;
		}
		page_needs[cp.child_page].insert(cp.page);
	}
	needs_offset.push_back(0);
	for (const HashSet<uint32_t> &page : page_needs) {
		for (uint32_t needed : page) {
			needs.push_back(needed);
		}
		needs_offset.push_back(needs.size());
	}
	return true;
}

bool VirtualGeometryPages::build(const Array &p_arrays, uint32_t p_vertex_count, const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedInt32Array &p_indices) {
	if (uint64_t(p_vertex_count) * measure_vertex_size(p_arrays, p_vertex_count) > INT32_MAX) {
		return false; // The renderer can't convert that many at once.
	}
	Array arrays = p_arrays.duplicate();
	arrays[Mesh::ARRAY_INDEX] = Variant();
	PackedByteArray skin;
	if (arrays[Mesh::ARRAY_BONES].get_type() != Variant::NIL) {
		const PackedInt32Array bones = arrays[Mesh::ARRAY_BONES];
		const PackedFloat32Array weights = arrays[Mesh::ARRAY_WEIGHTS];
		const uint32_t influences = bones.size() / p_vertex_count;
		const int bone_count = VirtualMesh::count_bones(p_ranges.size() / VirtualMesh::RANGE_STRIDE, cluster_skin, bone_pairs);
		if (bone_count == 0 || (influences != 4 && influences != 8) || uint64_t(bones.size()) != uint64_t(p_vertex_count) * influences || weights.size() != bones.size()) {
			return false;
		}
		skin = VirtualGeometryCuller::build_vertex_skin(bones, weights);
		skin_stride = influences * 2 * sizeof(uint16_t);
		bone_bounds = measure_bone_bounds(arrays, bone_count);
		arrays[Mesh::ARRAY_BONES] = Variant();
		arrays[Mesh::ARRAY_WEIGHTS] = Variant();
	}
	RenderingServerTypes::SurfaceData surface;
	const RenderingServer *rs = RenderingServer::get_singleton();
	ERR_FAIL_COND_V(RenderingServer::get_singleton()->mesh_create_surface_data_from_arrays(&surface, RSE::PRIMITIVE_TRIANGLES, arrays) != OK, false);
	format = surface.format;
	uint32_t offsets[RSE::ARRAY_MAX];
	uint32_t surface_skin_stride = 0;
	rs->mesh_surface_make_offsets_from_format(format, p_vertex_count, 0, offsets, position_stride, normal_stride, attribute_stride, surface_skin_stride);
	ERR_FAIL_COND_V(uint64_t(surface.vertex_data.size()) != uint64_t(p_vertex_count) * (position_stride + normal_stride) || uint64_t(surface.attribute_data.size()) != uint64_t(p_vertex_count) * attribute_stride, false);

	// Vertices can differ in the arrays and still be the same for the renderer.
	const uint32_t strides[] = { position_stride, normal_stride, attribute_stride };
	const uint8_t *parts[] = { surface.vertex_data.ptr(), surface.vertex_data.ptr() + uint64_t(p_vertex_count) * position_stride, surface.attribute_data.ptr() };
	LocalVector<meshopt_Stream> streams;
	for (uint32_t i = 0; i < std_size(strides); i++) {
		if (strides[i] > 0) {
			streams.push_back({ parts[i], strides[i], strides[i] });
		}
	}
	if (skin_stride > 0) {
		streams.push_back({ skin.ptr(), skin_stride, skin_stride });
	}
	LocalVector<uint32_t> number_of; // Each vertex, equal ones have the same.
	number_of.resize(p_vertex_count);
	LocalVector<uint32_t> first_of; // The first vertex with a number.
	first_of.reserve(meshopt_generateVertexRemapMulti(number_of.ptr(), nullptr, p_vertex_count, p_vertex_count, streams.ptr(), streams.size()));
	for (uint32_t v = 0; v < p_vertex_count; v++) {
		if (number_of[v] == first_of.size()) {
			first_of.push_back(v);
		}
	}
	PackedInt32Array merged = p_indices;
	int32_t *w_merged = merged.ptrw();
	for (int64_t i = 0; i < merged.size(); i++) {
		ERR_FAIL_COND_V(w_merged[i] < 0 || uint32_t(w_merged[i]) >= p_vertex_count, false);
		w_merged[i] = first_of[number_of[w_merged[i]]];
	}

	if (!build_layout(p_lod, p_ranges, merged, p_vertex_count) || uint64_t(page_count) * get_page_size() > UINT32_MAX) {
		return false;
	}
	data.resize(page_count * get_page_size());
	uint8_t *out = data.ptr();
	for (uint32_t page = 0; page < page_count; page++) {
		const uint32_t *source = &source_vertices[size_t(page) * page_vertices];
		for (uint32_t i = 0; i < std_size(strides); i++) {
			const uint32_t stride = strides[i];
			for (uint32_t v = 0; stride > 0 && v < page_vertices; v++) {
				memcpy(out, parts[i] + uint64_t(source[v]) * stride, stride);
				out += stride;
			}
		}
		memcpy(out, &indices[size_t(page) * page_indices], page_indices * sizeof(uint16_t));
		out += page_indices * sizeof(uint16_t);
		for (uint32_t v = 0; skin_stride > 0 && v < page_vertices; v++) {
			memcpy(out, skin.ptr() + uint64_t(source[v]) * skin_stride, skin_stride);
			out += skin_stride;
		}
	}
	source_vertices.reset(); // Only needed to get here.
	indices.reset();
	_update_stamp();
	return true;
}

uint32_t VirtualGeometryPages::measure_vertex_size(const Array &p_arrays, uint32_t p_vertex_count) {
	LocalVector<uint32_t> first;
	first.push_back(0);
	RenderingServerTypes::SurfaceData surface;
	ERR_FAIL_COND_V(RenderingServer::get_singleton()->mesh_create_surface_data_from_arrays(&surface, RSE::PRIMITIVE_TRIANGLES, gather_vertices(p_arrays, first, p_vertex_count)) != OK, 0);
	return surface.vertex_data.size() + surface.attribute_data.size() + surface.skin_data.size();
}

PackedFloat32Array VirtualGeometryPages::measure_bone_bounds(const Array &p_arrays, uint32_t p_bone_count) {
	const PackedVector3Array vertices = p_arrays[Mesh::ARRAY_VERTEX];
	const PackedInt32Array bones = p_arrays[Mesh::ARRAY_BONES];
	const PackedFloat32Array weights = p_arrays[Mesh::ARRAY_WEIGHTS];
	const int influences = bones.size() / vertices.size();
	LocalVector<AABB> boxes;
	boxes.resize(p_bone_count);
	for (AABB &box : boxes) {
		box.size = Vector3(-1, -1, -1); // Moves nothing.
	}
	for (int i = 0; i < bones.size(); i++) {
		const uint32_t bone = bones[i];
		if (weights[i] <= 0.0f || bone >= p_bone_count) {
			continue;
		}
		const Vector3 &vertex = vertices[i / influences];
		if (boxes[bone].size.x >= 0) {
			boxes[bone].expand_to(vertex);
		} else {
			boxes[bone] = AABB(vertex, Vector3());
		}
	}
	PackedFloat32Array bounds;
	for (const AABB &box : boxes) {
		bounds.append_array({ float(box.position.x), float(box.position.y), float(box.position.z), float(box.size.x), float(box.size.y), float(box.size.z) });
	}
	return bounds;
}

uint32_t VirtualGeometryPages::get_page_size() const {
	return page_vertices * (get_vertex_size() + skin_stride) + page_indices * sizeof(uint16_t);
}

const uint8_t *VirtualGeometryPages::get_page(uint32_t p_page) const {
	const uint64_t from = uint64_t(p_page) * get_page_size();
	return from < data.size() ? &data[from] : nullptr;
}

const uint16_t *VirtualGeometryPages::get_root_indices(uint32_t p_page) const {
	ERR_FAIL_COND_V(p_page >= root_page_count, nullptr);
	return reinterpret_cast<const uint16_t *>(get_page(p_page) + page_vertices * get_vertex_size());
}

const uint8_t *VirtualGeometryPages::get_root_skin(uint32_t p_page) const {
	ERR_FAIL_COND_V(p_page >= root_page_count, nullptr);
	return get_page(p_page) + page_vertices * get_vertex_size() + page_indices * sizeof(uint16_t);
}

void VirtualGeometryPages::_update_stamp() {
	const uint32_t low = hash_murmur3_buffer(data.ptr(), data.size());
	const uint32_t high = hash_murmur3_buffer(cluster_lod.ptr(), cluster_lod.size() * sizeof(float), low);
	stamp = uint64_t(high) << 32 | low;
}

// The file: a Header, the tables, and each page compressed by itself. The parts
// of a page go through the codecs of meshoptimizer first, which bring out what
// neighbouring vertices and triangles have in common. They hide from the
// compression that whole values repeat, as they do along the seams of the other
// parts, so each different value is stored only once.
namespace {

constexpr uint32_t MAX_PAGE_SIZE = 1 << 30;
constexpr uint32_t MAX_ROOT_DATA = 1 << 30;
constexpr uint32_t MAX_TABLE_DATA = 1 << 30;

struct Header {
	char magic[4] = { 'G', 'D', 'V', 'P' };
	uint32_t version = VirtualGeometryPages::FILE_VERSION;
	uint64_t stamp = 0;
	uint64_t format = 0;
	uint32_t page_vertices = 0;
	uint32_t page_indices = 0;
	uint32_t page_count = 0;
	uint32_t root_page_count = 0;
	uint32_t cluster_count = 0;
	uint32_t needs_count = 0;
	uint32_t position_stride = 0;
	uint32_t normal_stride = 0;
	uint32_t attribute_stride = 0;
	uint32_t packed_table_size = 0;
	uint32_t skin_stride = 0; // This and the rest are 0 if the mesh isn't skinned.
	uint32_t cluster_skin_size = 0;
	uint32_t bone_pairs_size = 0;
	uint32_t bone_count = 0;

	bool is_known() const { return memcmp(magic, Header().magic, sizeof(magic)) == 0 && version == VirtualGeometryPages::FILE_VERSION; }
	uint64_t get_table_size() const {
		return uint64_t(cluster_count) * (VirtualMesh::LOD_STRIDE + VirtualMesh::CULL_STRIDE + VirtualMesh::RANGE_STRIDE) * 4 + uint64_t(cluster_count) * sizeof(VirtualGeometryPages::ClusterPage) + uint64_t(needs_count) * 4 + (uint64_t(page_count) + 1) * (4 + 8) + (uint64_t(cluster_skin_size) + bone_pairs_size + uint64_t(bone_count) * 6) * 4;
	}
};
static_assert(sizeof(Header) == 80);

template <typename T>
void add_table(LocalVector<uint8_t> &r_tables, const T &p_table) {
	const uint32_t size = uint32_t(p_table.size()) * sizeof(p_table[0]);
	if (size > 0) {
		const uint32_t at = r_tables.size();
		r_tables.resize(at + size);
		memcpy(&r_tables[at], p_table.ptr(), size);
	}
}

template <typename T>
void take_table(const uint8_t *&r_from, T *r_table, uint32_t p_count) {
	if (p_count > 0) {
		memcpy(r_table, r_from, p_count * sizeof(T));
		r_from += p_count * sizeof(T);
	}
}

template <typename T>
bool read_table(const Ref<FileAccess> &p_file, T *r_table, uint64_t p_count) {
	return p_file->get_buffer(reinterpret_cast<uint8_t *>(r_table), p_count * sizeof(T)) == p_count * sizeof(T);
}

struct PackedPart {
	uint32_t size = 0;
	uint32_t value_count = 0; // Different ones. If not all are, a reference for each vertex follows.
};

// A vertex refers to its value by how many different values came before it, less
// the number of its own. 0 is the next new one. All low bytes come first.
void encode_references(const LocalVector<uint32_t> &p_value_of, uint8_t *r_references) {
	const uint32_t count = p_value_of.size();
	uint32_t values = 0;
	for (uint32_t i = 0; i < count; i++) {
		uint32_t reference = 0;
		if (p_value_of[i] == values) {
			values++;
		} else {
			reference = values - p_value_of[i];
		}
		r_references[i] = reference & 0xFF;
		r_references[count + i] = reference >> 8;
	}
}

// Moves the values at the start of r_values to every vertex that has them. From the
// last vertex on: no value is needed after its place was taken.
template <uint32_t STRIDE>
bool spread_values(const uint8_t *p_references, uint32_t p_count, uint32_t p_stride, uint32_t p_value_count, uint8_t *r_values) {
	const uint32_t stride = STRIDE > 0 ? STRIDE : p_stride;
	uint32_t values = p_value_count;
	for (uint32_t i = p_count; i-- > 0;) {
		const uint32_t reference = p_references[i] | uint32_t(p_references[p_count + i]) << 8;
		if (reference > values || values == 0) {
			return false;
		}
		const uint32_t value = reference == 0 ? --values : values - reference;
		if (value != i) {
			memcpy(r_values + i * stride, r_values + value * stride, stride);
		}
	}
	return values == 0;
}

bool decode_references(const uint8_t *p_references, uint32_t p_count, uint32_t p_stride, uint32_t p_value_count, uint8_t *r_values) {
	switch (p_stride) {
		case 4:
			return spread_values<4>(p_references, p_count, p_stride, p_value_count, r_values);
		case 8:
			return spread_values<8>(p_references, p_count, p_stride, p_value_count, r_values);
		case 12:
			return spread_values<12>(p_references, p_count, p_stride, p_value_count, r_values);
		case 16:
			return spread_values<16>(p_references, p_count, p_stride, p_value_count, r_values);
		default:
			return spread_values<0>(p_references, p_count, p_stride, p_value_count, r_values);
	}
}

} // namespace

LocalVector<uint8_t> VirtualGeometryPages::_encode_page(const uint8_t *p_page) const {
	LocalVector<uint8_t> encoded; // A PackedPart for each part, then the parts.
	encoded.resize_initialized(PART_MAX * sizeof(PackedPart)); // Parts that are left out have no size.
	LocalVector<uint8_t> part;
	LocalVector<uint32_t> value_of; // Each vertex.
	value_of.resize(page_vertices);
	LocalVector<uint8_t> values;
	for (uint32_t i = 0; i < PART_MAX; i++) {
		PackedPart info;
		const uint32_t stride = _get_part_stride(i);
		if (i == PART_INDICES) {
			const uint16_t *part_indices = reinterpret_cast<const uint16_t *>(p_page);
			part.resize(meshopt_encodeIndexSequenceBound(page_indices, page_vertices));
			info.size = meshopt_encodeIndexSequence(part.ptr(), part.size(), part_indices, page_indices);
			p_page += page_indices * sizeof(uint16_t);
		} else if (stride > 0) {
			info.value_count = meshopt_generateVertexRemap(value_of.ptr(), nullptr, page_vertices, p_page, page_vertices, stride);
			values.resize(info.value_count * stride);
			meshopt_remapVertexBuffer(values.ptr(), p_page, page_vertices, stride, value_of.ptr());
			part.resize(meshopt_encodeVertexBufferBound(info.value_count, stride));
			info.size = meshopt_encodeVertexBuffer(part.ptr(), part.size(), values.ptr(), info.value_count, stride);
			p_page += page_vertices * stride;
		} else {
			continue;
		}
		ERR_FAIL_COND_V(info.size == 0, LocalVector<uint8_t>());
		memcpy(&encoded[i * sizeof(PackedPart)], &info, sizeof(info));
		const uint32_t at = encoded.size();
		const bool has_references = i != PART_INDICES && info.value_count < page_vertices;
		encoded.resize(at + info.size + (has_references ? page_vertices * 2 : 0));
		memcpy(&encoded[at], part.ptr(), info.size);
		if (has_references) {
			encode_references(value_of, &encoded[at + info.size]);
		}
	}
	LocalVector<uint8_t> packed; // The size before, then the rest.
	const uint32_t encoded_size = encoded.size();
	packed.resize(sizeof(uint32_t) + Compression::get_max_compressed_buffer_size(encoded_size));
	memcpy(packed.ptr(), &encoded_size, sizeof(encoded_size));
	const int64_t packed_size = Compression::compress(packed.ptr() + sizeof(uint32_t), encoded.ptr(), encoded_size);
	ERR_FAIL_COND_V(packed_size <= 0, LocalVector<uint8_t>());
	packed.resize(sizeof(uint32_t) + packed_size);
	return packed;
}

bool VirtualGeometryPages::_decode_page(const LocalVector<uint8_t> &p_packed, LocalVector<uint8_t> &r_buffer, uint8_t *r_page) const {
	uint32_t encoded_size = 0;
	if (p_packed.size() <= sizeof(encoded_size)) {
		return false;
	}
	memcpy(&encoded_size, p_packed.ptr(), sizeof(encoded_size));
	// No codec makes a page more than a little larger.
	if (encoded_size < PART_MAX * sizeof(PackedPart) || encoded_size > 2 * get_page_size() + 4096) {
		return false;
	}
	r_buffer.resize(encoded_size);
	if (Compression::decompress(r_buffer.ptr(), encoded_size, p_packed.ptr() + sizeof(uint32_t), p_packed.size() - sizeof(uint32_t)) != encoded_size) {
		return false;
	}
	PackedPart parts[PART_MAX];
	memcpy(parts, r_buffer.ptr(), sizeof(parts));
	const uint8_t *from = r_buffer.ptr() + sizeof(parts);
	uint32_t left = encoded_size - sizeof(parts);
	const uint16_t *decoded_indices = nullptr;
	for (uint32_t i = 0; i < PART_MAX; i++) {
		const uint32_t size = parts[i].size;
		const uint32_t value_count = parts[i].value_count;
		if (size > left) {
			return false;
		}
		left -= size;
		const uint32_t stride = _get_part_stride(i);
		if (i == PART_INDICES) {
			uint16_t *part_indices = reinterpret_cast<uint16_t *>(r_page);
			if (meshopt_decodeIndexSequence(part_indices, page_indices, from, size) != 0) {
				return false;
			}
			for (uint32_t k = 0; k < page_indices; k++) {
				if (part_indices[k] >= page_vertices) {
					return false;
				}
			}
			decoded_indices = part_indices;
			r_page += page_indices * sizeof(uint16_t);
		} else if (stride > 0) {
			if (value_count == 0 || value_count > page_vertices || meshopt_decodeVertexBuffer(r_page, value_count, stride, from, size) != 0) {
				return false;
			}
			if (value_count < page_vertices) {
				if (left < page_vertices * 2 || !decode_references(from + size, page_vertices, stride, value_count, r_page)) {
					return false;
				}
				from += page_vertices * 2;
				left -= page_vertices * 2;
			}
			if (i == PART_SKIN && !_check_bones(reinterpret_cast<const uint16_t *>(r_page), decoded_indices)) {
				return false;
			}
			r_page += page_vertices * stride;
		}
		from += size;
	}
	return true;
}

// False if a vertex that is drawn refers to a bone that no pose has.
bool VirtualGeometryPages::_check_bones(const uint16_t *p_skin, const uint16_t *p_indices) const {
	const uint32_t bone_count = get_bone_count();
	const uint32_t values = skin_stride / sizeof(uint16_t);
	for (uint32_t i = 0; i < page_indices; i++) {
		const uint16_t *vertex = p_skin + p_indices[i] * values;
		for (uint32_t k = 0; k < values; k += 8) { // Four bones, then their weights.
			for (uint32_t j = k; j < k + 4; j++) {
				if (vertex[j + 4] > 0 && vertex[j] >= bone_count) {
					return false;
				}
			}
		}
	}
	return true;
}

uint32_t VirtualGeometryPages::_get_part_stride(uint32_t p_part) const {
	const uint32_t strides[PART_MAX] = { position_stride, normal_stride, attribute_stride, sizeof(uint16_t), skin_stride };
	return strides[p_part];
}

Error VirtualGeometryPages::save(const String &p_path) const {
	ERR_FAIL_COND_V_MSG(is_in_file(), ERR_UNAVAILABLE, "Pages that are in a file can't be saved again: copy the file.");
	ERR_FAIL_COND_V(data.size() != uint64_t(page_count) * get_page_size() || data.is_empty(), ERR_UNCONFIGURED);
	Header header;
	header.stamp = stamp;
	header.format = format;
	header.page_vertices = page_vertices;
	header.page_indices = page_indices;
	header.page_count = page_count;
	header.root_page_count = root_page_count;
	header.cluster_count = cluster_pages.size();
	header.needs_count = needs.size();
	header.position_stride = position_stride;
	header.normal_stride = normal_stride;
	header.attribute_stride = attribute_stride;
	header.skin_stride = skin_stride;
	header.cluster_skin_size = cluster_skin.size();
	header.bone_pairs_size = bone_pairs.size();
	header.bone_count = get_bone_count();

	ERR_FAIL_COND_V(header.get_table_size() > MAX_TABLE_DATA, ERR_CANT_CREATE);

	LocalVector<LocalVector<uint8_t>> packed;
	packed.resize(page_count);
	LocalVector<uint64_t> offsets; // From the end of the tables.
	offsets.push_back(0);
	for (uint32_t i = 0; i < page_count; i++) {
		packed[i] = _encode_page(get_page(i));
		ERR_FAIL_COND_V(packed[i].is_empty(), ERR_CANT_CREATE);
		offsets.push_back(offsets[i] + packed[i].size());
	}

	LocalVector<uint8_t> tables;
	tables.reserve(header.get_table_size());
	add_table(tables, cluster_lod);
	add_table(tables, cluster_cull);
	add_table(tables, cluster_ranges);
	add_table(tables, cluster_pages);
	add_table(tables, needs);
	add_table(tables, needs_offset);
	add_table(tables, offsets);
	add_table(tables, cluster_skin);
	add_table(tables, bone_pairs);
	add_table(tables, bone_bounds);
	LocalVector<uint8_t> packed_tables;
	packed_tables.resize(Compression::get_max_compressed_buffer_size(tables.size()));
	const int64_t packed_table_size = Compression::compress(packed_tables.ptr(), tables.ptr(), tables.size());
	ERR_FAIL_COND_V(packed_table_size <= 0, ERR_CANT_CREATE);
	header.packed_table_size = packed_table_size;

	Error err = OK;
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::WRITE, &err);
	ERR_FAIL_COND_V_MSG(f.is_null(), err, vformat("Can't write \"%s\".", p_path));
	f->store_buffer(reinterpret_cast<const uint8_t *>(&header), sizeof(header));
	f->store_buffer(packed_tables.ptr(), packed_table_size);
	for (const LocalVector<uint8_t> &page : packed) {
		f->store_buffer(page.ptr(), page.size());
	}
	return f->get_error();
}

bool VirtualGeometryPages::is_file_current(const String &p_path) {
	const Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	Header header;
	return f.is_valid() && read_table(f, &header, 1) && header.is_known();
}

Error VirtualGeometryPages::open(const String &p_path) {
	ERR_FAIL_COND_V(page_count != 0, ERR_ALREADY_IN_USE);
	Error err = OK;
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ, &err);
	ERR_FAIL_COND_V_MSG(f.is_null(), err, vformat("Can't open \"%s\".", p_path));

	Header header;
	ERR_FAIL_COND_V_MSG(!read_table(f, &header, 1) || !header.is_known(), ERR_FILE_UNRECOGNIZED, vformat("\"%s\" has no virtual geometry of this engine version. Import or save it again.", p_path));
	const uint64_t length = f->get_length();
	const uint64_t page_size = uint64_t(header.page_vertices) * (uint64_t(header.position_stride) + header.normal_stride + header.attribute_stride + header.skin_stride) + uint64_t(header.page_indices) * sizeof(uint16_t);
	ERR_FAIL_COND_V(header.page_vertices == 0 || header.page_vertices > 65536 || page_size > MAX_PAGE_SIZE || header.position_stride == 0 || header.page_indices == 0 || header.page_indices % 6 != 0, ERR_FILE_CORRUPT);
	ERR_FAIL_COND_V(header.cluster_count == 0 || header.root_page_count == 0 || header.root_page_count > header.page_count || sizeof(Header) + uint64_t(header.packed_table_size) > length || header.get_table_size() > MAX_TABLE_DATA, ERR_FILE_CORRUPT);
	ERR_FAIL_COND_V(header.root_page_count * page_size > MAX_ROOT_DATA, ERR_FILE_CORRUPT);
	// The decoder and the renderer take these on trust.
	ERR_FAIL_COND_V((header.format & RSE::ARRAY_FORMAT_VERTEX) == 0 || (header.format & (RSE::ARRAY_FORMAT_BONES | RSE::ARRAY_FORMAT_WEIGHTS | RSE::ARRAY_FLAG_USE_2D_VERTICES)) != 0, ERR_FILE_CORRUPT);
	ERR_FAIL_COND_V(((header.format >> RSE::ARRAY_FLAG_FORMAT_VERSION_SHIFT) & RSE::ARRAY_FLAG_FORMAT_VERSION_MASK) != (RSE::ARRAY_FLAG_FORMAT_CURRENT_VERSION >> RSE::ARRAY_FLAG_FORMAT_VERSION_SHIFT), ERR_FILE_CORRUPT);
	uint32_t array_offsets[RSE::ARRAY_MAX];
	uint32_t strides[4];
	RenderingServer::get_singleton()->mesh_surface_make_offsets_from_format(header.format, header.page_vertices, 0, array_offsets, strides[0], strides[1], strides[2], strides[3]);
	ERR_FAIL_COND_V(header.position_stride != strides[0] || header.normal_stride != strides[1] || header.attribute_stride != strides[2] || strides[3] != 0, ERR_FILE_CORRUPT);
	ERR_FAIL_COND_V(header.skin_stride != 0 && header.skin_stride != 16 && header.skin_stride != 32, ERR_FILE_CORRUPT);
	ERR_FAIL_COND_V((header.skin_stride != 0) != (header.bone_count != 0) || (header.skin_stride == 0 && (header.cluster_skin_size != 0 || header.bone_pairs_size != 0)), ERR_FILE_CORRUPT);

	// Filled in only when all of it is right, so a broken file leaves no pages.
	const uint32_t clusters = header.cluster_count;
	PackedFloat32Array lod;
	PackedFloat32Array cull;
	PackedInt32Array ranges;
	LocalVector<ClusterPage> in_pages;
	LocalVector<uint32_t> needed;
	LocalVector<uint32_t> needed_offset;
	LocalVector<uint64_t> offsets;
	PackedInt32Array skin;
	PackedFloat32Array pairs;
	PackedFloat32Array bounds;
	lod.resize(clusters * VirtualMesh::LOD_STRIDE);
	cull.resize(clusters * VirtualMesh::CULL_STRIDE);
	ranges.resize(clusters * VirtualMesh::RANGE_STRIDE);
	in_pages.resize(clusters);
	needed.resize(header.needs_count);
	needed_offset.resize(header.page_count + 1);
	offsets.resize(header.page_count + 1);
	skin.resize(header.cluster_skin_size);
	pairs.resize(header.bone_pairs_size);
	bounds.resize(header.bone_count * 6);
	LocalVector<uint8_t> packed_tables;
	LocalVector<uint8_t> tables;
	packed_tables.resize(header.packed_table_size);
	tables.resize(header.get_table_size());
	ERR_FAIL_COND_V(!read_table(f, packed_tables.ptr(), packed_tables.size()) || Compression::decompress(tables.ptr(), tables.size(), packed_tables.ptr(), packed_tables.size()) != tables.size(), ERR_FILE_CORRUPT);
	const uint8_t *from = tables.ptr();
	take_table(from, lod.ptrw(), lod.size());
	take_table(from, cull.ptrw(), cull.size());
	take_table(from, ranges.ptrw(), ranges.size());
	take_table(from, in_pages.ptr(), in_pages.size());
	take_table(from, needed.ptr(), needed.size());
	take_table(from, needed_offset.ptr(), needed_offset.size());
	take_table(from, offsets.ptr(), offsets.size());
	take_table(from, skin.ptrw(), skin.size());
	take_table(from, pairs.ptrw(), pairs.size());
	take_table(from, bounds.ptrw(), bounds.size());

	for (const float &value : lod) {
		ERR_FAIL_COND_V(!Math::is_finite(value), ERR_FILE_CORRUPT);
	}
	for (const float &value : cull) {
		ERR_FAIL_COND_V(!Math::is_finite(value), ERR_FILE_CORRUPT);
	}
	for (const float &value : bounds) {
		ERR_FAIL_COND_V(!Math::is_finite(value), ERR_FILE_CORRUPT);
	}
	ERR_FAIL_COND_V(header.skin_stride != 0 && VirtualMesh::count_bones(clusters, skin, pairs) != int(header.bone_count), ERR_FILE_CORRUPT);
	const int32_t *range = ranges.ptr();
	const float *sphere = lod.ptr();
	for (uint32_t c = 0; c < clusters; c++, range += VirtualMesh::RANGE_STRIDE, sphere += VirtualMesh::LOD_STRIDE) {
		const ClusterPage &cp = in_pages[c];
		ERR_FAIL_COND_V(cp.page >= header.page_count || (cp.child_page != NO_PAGE && cp.child_page >= header.page_count), ERR_FILE_CORRUPT);
		ERR_FAIL_COND_V(sphere[VirtualMesh::LOD_STRIDE - 1] == FLT_MAX && cp.page >= header.root_page_count, ERR_FILE_CORRUPT); // Roots are always loaded.
		ERR_FAIL_COND_V(range[0] < 0 || range[1] < 0 || int64_t(range[0]) + range[1] > header.page_indices, ERR_FILE_CORRUPT);
	}
	ERR_FAIL_COND_V(needed_offset[0] != 0 || needed_offset[header.page_count] != header.needs_count || offsets[header.page_count] > length - sizeof(Header) - header.packed_table_size, ERR_FILE_CORRUPT);
	for (uint32_t i = 0; i < header.page_count; i++) {
		ERR_FAIL_COND_V(needed_offset[i] > needed_offset[i + 1] || needed_offset[i + 1] > header.needs_count || offsets[i] >= offsets[i + 1], ERR_FILE_CORRUPT);
		for (uint32_t n = needed_offset[i]; n < needed_offset[i + 1]; n++) {
			ERR_FAIL_COND_V(needed[n] >= i, ERR_FILE_CORRUPT);
		}
	}
	for (uint64_t &offset : offsets) {
		offset += sizeof(Header) + header.packed_table_size;
	}

	stamp = header.stamp;
	format = header.format;
	page_vertices = header.page_vertices;
	page_indices = header.page_indices;
	position_stride = header.position_stride;
	normal_stride = header.normal_stride;
	attribute_stride = header.attribute_stride;
	skin_stride = header.skin_stride;
	bone_bounds = bounds; // Pages are checked against it.
	file_path = p_path;
	file_offsets = offsets;
	LocalVector<uint32_t> roots;
	for (uint32_t i = 0; i < header.root_page_count; i++) {
		roots.push_back(i);
	}
	LocalVector<uint8_t> root_data;
	root_data.resize(header.root_page_count * page_size);
	err = read_pages(roots, root_data.ptr());
	ERR_FAIL_COND_V(err != OK, err);
	data = root_data;
	cluster_lod = lod;
	cluster_cull = cull;
	cluster_ranges = ranges;
	cluster_skin = skin;
	bone_pairs = pairs;
	cluster_pages = in_pages;
	needs = needed;
	needs_offset = needed_offset;
	root_page_count = header.root_page_count;
	page_count = header.page_count;
	return OK;
}

Error VirtualGeometryPages::read_pages(const LocalVector<uint32_t> &p_pages, uint8_t *r_data) const {
	Error err = OK;
	// Opened each time, so an importer can replace the file.
	Ref<FileAccess> f = FileAccess::open(file_path, FileAccess::READ, &err);
	if (f.is_null()) {
		return err;
	}
	Header header;
	if (!read_table(f, &header, 1) || !header.is_known() || header.stamp != stamp) {
		return ERR_FILE_UNRECOGNIZED;
	}
	const uint32_t page_size = get_page_size();
	LocalVector<uint8_t> packed;
	LocalVector<uint8_t> buffer;
	for (uint32_t i = 0; i < p_pages.size(); i++) {
		const uint64_t from = file_offsets[p_pages[i]];
		const uint64_t size = file_offsets[p_pages[i] + 1] - from;
		if (size > 2 * uint64_t(page_size) + 4096) {
			return ERR_FILE_CORRUPT;
		}
		packed.resize(size);
		f->seek(from);
		if (!read_table(f, packed.ptr(), size) || !_decode_page(packed, buffer, r_data + uint64_t(i) * page_size)) {
			return ERR_FILE_CORRUPT;
		}
	}
	return OK;
}

bool VirtualGeometryPages::is_file_replaced() const {
	Ref<FileAccess> f = is_in_file() ? FileAccess::open(file_path, FileAccess::READ) : Ref<FileAccess>();
	Header header;
	return f.is_valid() && read_table(f, &header, 1) && header.is_known() && header.stamp != stamp;
}

bool VirtualGeometryPages::restore(Array &r_arrays, PackedInt32Array &r_ranges, PackedInt32Array &r_indices) const {
	const uint32_t page_size = get_page_size();
	const uint64_t vertex_count = uint64_t(page_count) * page_vertices;
	const uint64_t index_count = uint64_t(page_count) * page_indices;
	if (page_count == 0 || vertex_count * (get_vertex_size() + skin_stride) > uint64_t(INT32_MAX) || index_count > uint64_t(INT32_MAX)) {
		return false;
	}
	RenderingServerTypes::SurfaceData surface;
	surface.format = format;
	surface.primitive = RSE::PRIMITIVE_TRIANGLES;
	surface.vertex_count = vertex_count;
	surface.vertex_data.resize(vertex_count * (position_stride + normal_stride));
	surface.attribute_data.resize(vertex_count * attribute_stride);
	PackedInt32Array indices;
	indices.resize(index_count);
	uint8_t *vertices = surface.vertex_data.ptrw();
	uint8_t *attributes = surface.attribute_data.ptrw();
	int32_t *w_indices = indices.ptrw();
	const uint32_t influences = skin_stride / (2 * sizeof(uint16_t));
	PackedInt32Array bones;
	PackedFloat32Array weights;
	bones.resize(vertex_count * influences);
	weights.resize(vertex_count * influences);
	int32_t *w_bones = bones.ptrw();
	float *w_weights = weights.ptrw();

	LocalVector<uint32_t> one;
	one.resize(1);
	LocalVector<uint8_t> read;
	read.resize(page_size);
	const uint32_t position_size = page_vertices * position_stride;
	const uint32_t normal_size = page_vertices * normal_stride;
	const uint32_t attribute_size = page_vertices * attribute_stride;
	for (uint32_t page = 0; page < page_count; page++) {
		const uint8_t *from = get_page(page);
		if (from == nullptr) {
			one[0] = page;
			ERR_FAIL_COND_V_MSG(read_pages(one, read.ptr()) != OK, false, vformat("Can't read the virtual geometry in \"%s\".", file_path));
			from = read.ptr();
		}
		memcpy(vertices + uint64_t(page) * position_size, from, position_size);
		from += position_size;
		if (normal_size > 0) {
			memcpy(vertices + vertex_count * position_stride + uint64_t(page) * normal_size, from, normal_size);
			from += normal_size;
		}
		if (attribute_size > 0) {
			memcpy(attributes + uint64_t(page) * attribute_size, from, attribute_size);
			from += attribute_size;
		}
		const uint16_t *local = reinterpret_cast<const uint16_t *>(from);
		for (uint32_t i = 0; i < page_indices; i++) {
			*w_indices++ = page * page_vertices + local[i];
		}
		const uint16_t *skin = local + page_indices;
		for (uint32_t i = 0; i < page_vertices * influences; i += 4, skin += 8) {
			for (uint32_t k = 0; k < 4; k++) {
				*w_bones++ = skin[k];
				*w_weights++ = float(skin[4 + k] / 65535.0); // Rounds back to the same.
			}
		}
	}
	r_indices = indices;
	r_arrays = RenderingServer::get_singleton()->mesh_create_arrays_from_surface_data(surface);
	if (skin_stride > 0) {
		r_arrays[Mesh::ARRAY_BONES] = bones;
		r_arrays[Mesh::ARRAY_WEIGHTS] = weights;
	}
	r_ranges = cluster_ranges;
	int32_t *w_ranges = r_ranges.ptrw();
	for (uint32_t c = 0; c < cluster_pages.size(); c++) {
		w_ranges[c * VirtualMesh::RANGE_STRIDE] += cluster_pages[c].page * page_indices;
	}
	return true;
}
