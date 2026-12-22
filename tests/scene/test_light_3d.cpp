/**************************************************************************/
/*  test_light_3d.cpp                                                     */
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

TEST_FORCE_LINK(test_light_3d)

#ifndef _3D_DISABLED

#include "scene/3d/light_3d.h"
#include "scene/resources/placeholder_textures.h"

namespace TestLight3D {

TEST_CASE("[SceneTree][DirectionalLight3D] Projector") {
	DirectionalLight3D *light = memnew(DirectionalLight3D);

	SUBCASE("A light starts without one, and full light outside its area") {
		CHECK(light->get_projector().is_null());
		CHECK(light->get_projector_outside() == doctest::Approx(1.0));
		CHECK(light->get_projector_area().has_area());
	}

	SUBCASE("Setters") {
		Ref<PlaceholderTexture2D> texture;
		texture.instantiate();
		light->set_projector(texture);
		light->set_projector_area(Rect2(-10, 20, 30, 40));
		light->set_projector_height(-250.0);
		light->set_projector_outside(0.4);
		CHECK(light->get_projector() == texture);
		CHECK(light->get_projector_area() == Rect2(-10, 20, 30, 40));
		CHECK(light->get_projector_height() == doctest::Approx(-250.0));
		CHECK(light->get_projector_outside() == doctest::Approx(0.4));
	}

	SUBCASE("An area without a size is refused") {
		light->set_projector_area(Rect2(1, 2, 3, 4));
		ERR_PRINT_OFF;
		light->set_projector_area(Rect2(0, 0, 0, 5));
		light->set_projector_area(Rect2(0, 0, 5, -1));
		ERR_PRINT_ON;
		CHECK(light->get_projector_area() == Rect2(1, 2, 3, 4));
	}

	memdelete(light);
}

} // namespace TestLight3D

#endif // _3D_DISABLED
