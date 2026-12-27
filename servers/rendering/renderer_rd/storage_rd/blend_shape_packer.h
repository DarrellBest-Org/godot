/**************************************************************************/
/*  blend_shape_packer.h                                                  */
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

#include "core/templates/span.h"
#include "core/templates/vector.h"

namespace RendererRD {

// Most blend shapes of a character move a small part of it. This packs the data of a surface's blend shapes so that
// only the vertices a shape moves are kept, listed by vertex because that is how the skeleton shader reads them.
//
// What is left out has a known value: that of the vertex without any blend shape, or, for shapes stored as differences,
// one record that is the same for all vertices.
class BlendShapePacker {
public:
	// Must match skeleton.glsl.
	enum Storage : uint32_t {
		STORAGE_FULL, // Every vertex of every shape, as in SurfaceData.
		STORAGE_REST_LEFT_OUT, // Where a shape leaves the vertex as it is in the surface.
		STORAGE_RECORD_LEFT_OUT, // Where a shape holds the record at the start of the data.
	};

	// All sizes are in 32-bit words. A vertex has its position first, all positions come before the normals and tangents.
	struct Layout {
		uint32_t vertex_count = 0;
		uint32_t shape_count = 0;
		uint32_t position_words = 0;
		uint32_t normal_words = 0; // Normal and tangent.

		uint32_t record_words() const { return position_words + normal_words; }
		uint64_t shape_words() const { return uint64_t(vertex_count) * record_words(); }
	};

	// Packed data, in words: the record, where the entries of each vertex start (vertex_count + 1), the shape of each
	// entry, and the record of each entry. Returns STORAGE_FULL and leaves r_packed alone if packing is not worth it.
	static Storage pack(const Layout &p_layout, Span<uint8_t> p_vertices, Span<uint8_t> p_shapes, Vector<uint8_t> &r_packed);
	// The data as it was given to pack(). Empty if p_packed is damaged.
	static Vector<uint8_t> unpack(const Layout &p_layout, Storage p_storage, Span<uint8_t> p_vertices, Span<uint8_t> p_packed);
};

} // namespace RendererRD
