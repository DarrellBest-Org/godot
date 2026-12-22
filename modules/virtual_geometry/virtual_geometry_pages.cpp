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

#include "virtual_mesh.h"

#include "core/math/aabb.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"
#include "scene/resources/mesh.h"
#include "servers/rendering/rendering_server.h"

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
	uint32_t level = 0;
	uint32_t order = 0; // Along a curve through space.
	uint32_t vertex_count = 0;
	uint32_t index_count = 0;
	uint32_t page = 0;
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
		group.order = morton_order(Vector3(parent[0], parent[1], parent[2]), bounds);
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
	if (largest_vertices > 65536) {
		return false;
	}
	page_vertices = largest_vertices;
	// Room for as many indices as pages full of vertices need on average, and a bit more.
	page_indices = uint32_t(total_indices * page_vertices / total_vertices * 9 / 8);
	for (const Group &group : groups) {
		page_indices = MAX(page_indices, group.index_count);
	}
	page_indices += page_indices & 1; // Two are stored in one integer.

	groups.sort();

	// Fill the pages in order. A page never mixes levels, except for the roots.
	page_count = 0;
	uint32_t used_vertices = 0;
	uint32_t used_indices = 0;
	for (uint32_t g = 0; g < groups.size(); g++) {
		Group &group = groups[g];
		const bool same_kind = g > 0 && group.root == groups[g - 1].root && (group.root || group.level == groups[g - 1].level);
		if (!same_kind || used_vertices + group.vertex_count > page_vertices || used_indices + group.index_count > page_indices) {
			page_count++;
			used_vertices = 0;
			used_indices = 0;
		}
		group.page = page_count - 1;
		used_vertices += group.vertex_count; // Too many if groups share some.
		used_indices += group.index_count;
		if (group.root) {
			root_page_count = page_count;
		}
	}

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
	used_vertices = 0;
	used_indices = 0;
	for (uint32_t g = 0; g < groups.size(); g++) {
		const Group &group = groups[g];
		if (g > 0 && group.page != groups[g - 1].page) {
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

bool VirtualGeometryPages::build_vertices(const Array &p_arrays, uint32_t p_vertex_count) {
	const RenderingServer *rs = RenderingServer::get_singleton();
	RenderingServerTypes::SurfaceData surface;
	// The server counts the bytes of a surface in 32 bits.
	if (uint64_t(source_vertices.size()) * measure_vertex_size(p_arrays, p_vertex_count) > uint64_t(INT32_MAX)) {
		return false;
	}
	const Array arrays = gather_vertices(p_arrays, source_vertices, p_vertex_count);
	ERR_FAIL_COND_V(RenderingServer::get_singleton()->mesh_create_surface_data_from_arrays(&surface, RSE::PRIMITIVE_TRIANGLES, arrays) != OK, false);
	format = surface.format;
	vertex_data = surface.vertex_data;
	attribute_data = surface.attribute_data;
	uint32_t offsets[RSE::ARRAY_MAX];
	uint32_t skin_stride = 0;
	rs->mesh_surface_make_offsets_from_format(format, surface.vertex_count, 0, offsets, position_stride, normal_stride, attribute_stride, skin_stride);
	ERR_FAIL_COND_V(uint64_t(vertex_data.size()) != uint64_t(source_vertices.size()) * (position_stride + normal_stride), false);
	ERR_FAIL_COND_V(uint64_t(attribute_data.size()) != uint64_t(source_vertices.size()) * attribute_stride, false);
	source_vertices.reset(); // Only needed to get here.
	return true;
}

uint32_t VirtualGeometryPages::measure_vertex_size(const Array &p_arrays, uint32_t p_vertex_count) {
	LocalVector<uint32_t> first;
	first.push_back(0);
	RenderingServerTypes::SurfaceData surface;
	ERR_FAIL_COND_V(RenderingServer::get_singleton()->mesh_create_surface_data_from_arrays(&surface, RSE::PRIMITIVE_TRIANGLES, gather_vertices(p_arrays, first, p_vertex_count)) != OK, 0);
	return surface.vertex_data.size() + surface.attribute_data.size();
}

uint32_t VirtualGeometryPages::get_page_size() const {
	return page_vertices * get_vertex_size() + page_indices * sizeof(uint16_t);
}
