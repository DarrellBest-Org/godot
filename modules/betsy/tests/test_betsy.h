/**************************************************************************/
/*  test_betsy.h                                                          */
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

#include "core/config/project_settings.h"
#include "core/io/image.h"
#include "core/object/worker_thread_pool.h"

#include "tests/test_macros.h"

namespace TestBetsy {

constexpr int IMAGE_COUNT = 64;
constexpr int ROUNDS = 20;

static void _compress(void *p_userdata, uint32_t p_index) {
	Ref<Image> image = Image::create_empty(16, 16, false, Image::FORMAT_RGBA8);
	image->fill(Color(p_index / float(IMAGE_COUNT), 0.5, 0.25, 0.5));

	if (image->compress(Image::COMPRESS_S3TC) == OK && image->get_format() == Image::FORMAT_DXT5) {
		static_cast<SafeNumeric<int> *>(p_userdata)->increment();
	}
}

static int _compress_in_parallel(int p_rounds, int p_images) {
	SafeNumeric<int> compressed;
	WorkerThreadPool *pool = WorkerThreadPool::get_singleton();
	for (int i = 0; i < p_rounds; i++) {
		pool->wait_for_group_task_completion(pool->add_native_group_task(&_compress, &compressed, p_images, -1, true));
	}
	return compressed.get();
}

// Imports compress images on every thread of the pool. A compressor that itself needs a thread of the pool hangs here.
TEST_CASE("[SceneTree][Betsy] Every thread of the pool can compress images at the same time") {
	const String setting = "rendering/textures/vram_compression/cache_gpu_compressor";
	const Variant previous = ProjectSettings::get_singleton()->get_setting(setting);

	SUBCASE("One compressor for all images") {
		ProjectSettings::get_singleton()->set_setting(setting, true);
		CHECK(_compress_in_parallel(ROUNDS, IMAGE_COUNT) == ROUNDS * IMAGE_COUNT);
	}

	SUBCASE("A new compressor for each image") {
		// Making one compiles its shaders, so a few images are enough.
		ProjectSettings::get_singleton()->set_setting(setting, false);
		CHECK(_compress_in_parallel(1, 8) == 8);
	}

	ProjectSettings::get_singleton()->set_setting(setting, previous);
}

} // namespace TestBetsy
