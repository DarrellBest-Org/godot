/**************************************************************************/
/*  spirv_unused_code.h                                                   */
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

#include "core/templates/local_vector.h"

// Takes the work out of a fragment shader whose result nothing reads.
//
// A material is written once and compiled for every pass. In the depth prepass and the shadow maps most of what it works out (textures,
// noise, bent normals) goes into variables no output is made of. Drivers are expected to notice, but NVIDIA's keeps a good part of a large
// material, and pays for it on every pixel.
//
// The rules are those of any dead code elimination: what writes an output, a buffer or an image, or discards the pixel stays; so does
// everything those need, and every branch and loop that decides about them. The rest goes.
//
// The specialization constants of the pipeline are needed too: they say which of the material's results a pass takes. They stay in the
// module, for the driver to fill in as always.
class SpirvUnusedCode {
public:
	struct Constant {
		uint32_t id = 0;
		uint32_t value = 0;
	};

	// Returns false, with r_code left alone, when the module has anything in it that this does not know. It can then be used as it is.
	static bool remove(const uint32_t *p_code, uint32_t p_word_count, const Constant *p_constants, uint32_t p_constant_count, LocalVector<uint32_t> &r_code);
};
