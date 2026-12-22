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
class VirtualGeometryPages : public RefCounted {
	GDSOFTCLASS(VirtualGeometryPages, RefCounted);

public:
	static constexpr uint32_t NO_PAGE = 0xFFFFFFFF;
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

	LocalVector<ClusterPage> cluster_pages;
	PackedInt32Array cluster_ranges; // As in VirtualMesh, but offsets are inside the page.
	LocalVector<uint16_t> indices; // page_indices per page, relative to the page's vertices.
	LocalVector<uint32_t> source_vertices; // page_vertices per page.

	// The pages page i needs are needs[needs_offset[i]] to needs[needs_offset[i + 1] - 1].
	LocalVector<uint32_t> needs;
	LocalVector<uint32_t> needs_offset;

	// Vertices of all pages in the renderer's format.
	uint64_t format = 0;
	uint32_t position_stride = 0;
	uint32_t normal_stride = 0;
	uint32_t attribute_stride = 0;
	Vector<uint8_t> vertex_data; // All positions, then all normals and tangents.
	Vector<uint8_t> attribute_data;

	// Returns false if the clusters don't form groups, as in hand-made data.
	bool build_layout(const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedInt32Array &p_indices, uint32_t p_vertex_count, uint32_t p_target_vertices = TARGET_VERTICES);
	bool build_vertices(const Array &p_arrays, uint32_t p_vertex_count);

	// In bytes, of a vertex with these arrays.
	static uint32_t measure_vertex_size(const Array &p_arrays, uint32_t p_vertex_count);

	uint32_t get_vertex_size() const { return position_stride + normal_stride + attribute_stride; } // In bytes.
	uint32_t get_page_size() const; // In bytes.
};
