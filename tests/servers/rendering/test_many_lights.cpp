/**************************************************************************/
/*  test_many_lights.cpp                                                  */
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

TEST_FORCE_LINK(test_many_lights)

#include "core/config/project_settings.h"
#include "servers/rendering/renderer_rd/environment/many_lights.h"

namespace TestManyLights {

using RendererRD::ManyLights;

TEST_CASE("[ManyLights] Tiles cover every pixel") {
	CHECK(ManyLights::get_tile_count(Size2i(1, 1)) == Size2i(1, 1));
	CHECK(ManyLights::get_tile_count(Size2i(8, 16)) == Size2i(1, 2));
	CHECK(ManyLights::get_tile_count(Size2i(1920, 1080)) == Size2i(240, 135));
	CHECK_MESSAGE(ManyLights::get_tile_count(Size2i(1921, 1081)) == Size2i(241, 136), "A partly covered tile counts.");
}

TEST_CASE("[ManyLights] Off unless a project asks for it") {
	CHECK_FALSE(bool(GLOBAL_GET("rendering/ray_tracing/many_lights/enabled")));
	CHECK(int(GLOBAL_GET("rendering/ray_tracing/many_lights/samples_per_pixel")) == 2);
	CHECK(bool(GLOBAL_GET("rendering/ray_tracing/many_lights/denoise")));
}

} // namespace TestManyLights
