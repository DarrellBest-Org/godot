/**************************************************************************/
/*  virtual_geometry_pages.h                                              */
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

#include "core/math/aabb.h"
#include "core/object/ref_counted.h"
#include "core/templates/local_vector.h"
#include "core/variant/array.h"

class VirtualMesh;

// A VirtualMesh cut into pages that can be loaded and dropped on their own.
//
// A page holds whole groups of clusters, with its own copy of the vertices they
// use. The clusters of a group are always replaced together, so as long as a
// group is loaded or missing as a whole, a cut that keeps the group's coarser
// replacement while it is missing has no cracks.
//
// Pages are ordered from coarse to fine. The first ones hold the roots, which
// have to stay loaded; every other page needs only pages before it.
//
// The pages are either all in memory, or in a file that they are read from when
// needed, except for the roots. Nothing changes once they are built or opened, so
// any thread may use them.
class VirtualGeometryPages : public RefCounted {
	GDSOFTCLASS(VirtualGeometryPages, RefCounted);

public:
	static constexpr uint32_t NO_PAGE = 0xFFFFFFFF;
	static constexpr uint32_t FILE_VERSION = 3; // Raise it when what is in the files changes.
	static constexpr uint32_t TARGET_VERTICES = 4096; // Per page, more if one group needs it.

	struct ClusterPage {
		uint32_t page = 0;
		uint32_t child_page = NO_PAGE; // Holds the finer clusters this one replaces.
	};

	// Size of every page, so any page fits in any slot.
	uint32_t page_vertices = 0;
	uint32_t page_indices = 0;
	uint32_t page_count = 0;
	uint32_t root_page_count = 0;
	uint64_t stamp = 0; // Differs for different content.

	LocalVector<ClusterPage> cluster_pages;
	PackedFloat32Array cluster_lod; // This and the next as in VirtualMesh.
	PackedFloat32Array cluster_cull;
	PackedInt32Array cluster_ranges; // Also, but offsets are inside the page.

	// Empty if the mesh isn't skinned.
	PackedInt32Array cluster_skin; // This and the next as in VirtualMesh.
	PackedFloat32Array bone_pairs;
	PackedFloat32Array bone_bounds; // For each bone the box around the vertices it moves: position and size, below 0 if there are none.

	// The pages page i needs are needs[needs_offset[i]] to needs[needs_offset[i + 1] - 1].
	LocalVector<uint32_t> needs;
	LocalVector<uint32_t> needs_offset;

	// Only after build_layout().
	LocalVector<uint16_t> indices; // page_indices per page, relative to the page's vertices.
	LocalVector<uint32_t> source_vertices; // page_vertices per page.

	uint64_t format = 0; // Of the vertices, as the renderer needs them.
	uint32_t position_stride = 0;
	uint32_t normal_stride = 0;
	uint32_t attribute_stride = 0;
	uint32_t skin_stride = 0; // Of the bones and weights, which aren't in the format.

private:
	// In a page: positions, normals and tangents, attributes, indices, bones and weights.
	LocalVector<uint8_t> data; // Of all pages, or only of the roots.
	String file_path; // Null if all pages are in memory.
	LocalVector<uint64_t> file_offsets; // Of each page, and the end of the last one.

	enum PagePart {
		PART_POSITIONS,
		PART_NORMALS,
		PART_ATTRIBUTES,
		PART_INDICES,
		PART_SKIN, // As from VirtualGeometryCuller::build_vertex_skin().
		PART_MAX,
	};

	void _update_stamp();
	uint32_t _get_part_stride(uint32_t p_part) const;
	LocalVector<uint8_t> _encode_page(const uint8_t *p_page) const; // Empty if it fails.
	bool _check_bones(const uint16_t *p_skin, const uint16_t *p_indices) const;
	bool _decode_page(const LocalVector<uint8_t> &p_packed, LocalVector<uint8_t> &r_buffer, uint8_t *r_page) const;

public:
	// Both return false if the clusters don't form groups, as in hand-made data.
	// If the arrays have bones, cluster_skin and bone_pairs have to be set before.
	bool build(const Array &p_arrays, uint32_t p_vertex_count, const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedInt32Array &p_indices);
	bool build_layout(const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedInt32Array &p_indices, uint32_t p_vertex_count, uint32_t p_target_vertices = TARGET_VERTICES);

	// In bytes, of a vertex with these arrays.
	static uint32_t measure_vertex_size(const Array &p_arrays, uint32_t p_vertex_count);
	// See bone_bounds.
	static PackedFloat32Array measure_bone_bounds(const Array &p_arrays, uint32_t p_bone_count);

	uint32_t get_vertex_size() const { return position_stride + normal_stride + attribute_stride; } // In bytes, without the bones and weights.
	uint32_t get_bone_count() const { return bone_bounds.size() / 6; }
	uint32_t get_page_size() const; // In bytes.

	// Null if the page has to be read from the file.
	const uint8_t *get_page(uint32_t p_page) const;
	const uint8_t *get_root_skin(uint32_t p_page) const;
	const uint16_t *get_root_indices(uint32_t p_page) const;
	bool is_in_file() const { return !file_path.is_empty(); }
	const String &get_file_path() const { return file_path; }

	Error save(const String &p_path) const;
	Error open(const String &p_path); // Reads all but the pages that are not roots.
	static bool is_file_current(const String &p_path); // Of this version of the engine.
	bool is_file_replaced() const; // By another mesh, after open().
	Error read_pages(const LocalVector<uint32_t> &p_pages, uint8_t *r_data) const;

	// The clusters as in a VirtualMesh, but every page keeps its own vertices.
	bool restore(Array &r_arrays, PackedInt32Array &r_ranges, PackedInt32Array &r_indices) const;
};
