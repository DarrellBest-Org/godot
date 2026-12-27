/**************************************************************************/
/*  test_blend_shape_packer.cpp                                           */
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

#include "tests/test_macros.h"

TEST_FORCE_LINK(test_blend_shape_packer)

#include "core/math/random_pcg.h"
#include "servers/rendering/renderer_rd/storage_rd/blend_shape_packer.h"

namespace TestBlendShapePacker {

using RendererRD::BlendShapePacker;

struct Shapes {
	BlendShapePacker::Layout layout;
	Vector<uint8_t> vertices;
	Vector<uint8_t> shapes;

	// p_moved of all vertices of each shape differ from the rest. If p_relative, the others hold one and the same record.
	Shapes(uint32_t p_vertices, uint32_t p_shapes, uint32_t p_position_words, uint32_t p_normal_words, double p_moved, bool p_relative) {
		layout.vertex_count = p_vertices;
		layout.shape_count = p_shapes;
		layout.position_words = p_position_words;
		layout.normal_words = p_normal_words;
		RandomPCG random(7);
		const uint64_t words = layout.shape_words();
		vertices.resize(words * 4);
		uint32_t *v = reinterpret_cast<uint32_t *>(vertices.ptrw());
		for (uint64_t i = 0; i < words; i++) {
			v[i] = random.rand();
		}
		shapes.resize(words * 4 * p_shapes);
		uint32_t *s = reinterpret_cast<uint32_t *>(shapes.ptrw());
		for (uint32_t i = 0; i < p_shapes; i++) {
			for (uint32_t j = 0; j < p_vertices; j++) {
				const bool moved = random.randd() < p_moved;
				for (uint32_t k = 0; k < layout.record_words(); k++) {
					const uint64_t at = k < p_position_words ? uint64_t(j) * p_position_words + k : uint64_t(p_vertices) * p_position_words + uint64_t(j) * p_normal_words + k - p_position_words;
					s[words * i + at] = moved ? random.rand() : (p_relative ? (k < p_position_words ? 0 : 0x7fff7fff) : v[at]);
				}
			}
		}
	}
};

TEST_CASE("[BlendShapePacker] Packing keeps every bit and only what moves") {
	const uint32_t layouts[][2] = { { 3, 2 }, { 3, 1 }, { 3, 0 }, { 2, 0 } };
	for (const uint32_t (&words)[2] : layouts) {
		for (int relative = 0; relative < 2; relative++) {
			const Shapes data(500, 20, words[0], words[1], 0.1, relative);
			Vector<uint8_t> packed;
			const BlendShapePacker::Storage storage = BlendShapePacker::pack(data.layout, data.vertices, data.shapes, packed);
			CHECK(storage == (relative ? BlendShapePacker::STORAGE_RECORD_LEFT_OUT : BlendShapePacker::STORAGE_REST_LEFT_OUT));
			CHECK(packed.size() < data.shapes.size() / 4);
			CHECK(BlendShapePacker::unpack(data.layout, storage, data.vertices, packed) == data.shapes);
		}
	}
}

TEST_CASE("[BlendShapePacker] Shapes that move nothing take next to no memory") {
	const Shapes data(500, 20, 3, 2, 0.0, false);
	Vector<uint8_t> packed;
	const BlendShapePacker::Storage storage = BlendShapePacker::pack(data.layout, data.vertices, data.shapes, packed);
	CHECK(storage == BlendShapePacker::STORAGE_REST_LEFT_OUT);
	CHECK(packed.size() == (5 + 501) * 4);
	CHECK(BlendShapePacker::unpack(data.layout, storage, data.vertices, packed) == data.shapes);
}

TEST_CASE("[BlendShapePacker] Shapes that move most of the surface stay as they are") {
	for (const double moved : { 0.7, 1.0 }) {
		const Shapes data(500, 20, 3, 2, moved, false);
		Vector<uint8_t> packed;
		CHECK(BlendShapePacker::pack(data.layout, data.vertices, data.shapes, packed) == BlendShapePacker::STORAGE_FULL);
		CHECK(packed.is_empty());
	}
}

TEST_CASE("[BlendShapePacker] Data that does not fit its layout is left alone") {
	Shapes data(500, 20, 3, 2, 0.1, false);
	Vector<uint8_t> packed;
	CHECK(BlendShapePacker::pack(BlendShapePacker::Layout(), data.vertices, data.shapes, packed) == BlendShapePacker::STORAGE_FULL);
	CHECK(BlendShapePacker::pack(data.layout, Vector<uint8_t>(), data.shapes, packed) == BlendShapePacker::STORAGE_FULL);
	BlendShapePacker::Layout wrong = data.layout;
	wrong.shape_count--;
	CHECK(BlendShapePacker::pack(wrong, data.vertices, data.shapes, packed) == BlendShapePacker::STORAGE_FULL);

	const BlendShapePacker::Storage storage = BlendShapePacker::pack(data.layout, data.vertices, data.shapes, packed);
	packed.resize(packed.size() - 4);
	ERR_PRINT_OFF;
	CHECK(BlendShapePacker::unpack(data.layout, storage, data.vertices, packed).is_empty());
	ERR_PRINT_ON;
}

} // namespace TestBlendShapePacker
