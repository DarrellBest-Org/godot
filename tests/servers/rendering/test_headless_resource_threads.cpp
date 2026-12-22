/**************************************************************************/
/*  test_headless_resource_threads.cpp                                    */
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

TEST_FORCE_LINK(test_headless_resource_threads)

#include "core/io/image.h"
#include "core/object/worker_thread_pool.h"
#include "servers/rendering/rendering_server.h"
#include "tests/test_tools.h"

namespace TestHeadlessResourceThreads {

constexpr int TASK_COUNT = 32;
constexpr int ROUNDS = 200;

// What a loading thread does for each model: make resources, use them, and free them again.
static void _create_and_free(void *p_userdata, uint32_t p_index) {
	SafeNumeric<int> *lost = static_cast<SafeNumeric<int> *>(p_userdata);
	RenderingServer *rs = RenderingServer::get_singleton();

	for (int i = 0; i < ROUNDS; i++) {
		RID texture = rs->texture_2d_create(Image::create_empty(4, 4, false, Image::FORMAT_RGBA8));
		RID shader = rs->shader_create();
		RID material = rs->material_create();
		RID mesh = rs->mesh_create();
		RID multimesh = rs->multimesh_create();
		rs->material_set_shader(material, shader);
		rs->mesh_set_blend_shape_count(mesh, int(p_index) + 1);

		if (rs->mesh_get_blend_shape_count(mesh) != int(p_index) + 1 || rs->texture_2d_get(texture).is_null()) {
			lost->increment();
		}

		rs->free_rid(multimesh);
		rs->free_rid(mesh);
		rs->free_rid(material);
		rs->free_rid(shader);
		rs->free_rid(texture);
	}
}

TEST_CASE("[SceneTree][RenderingServer] Threads can create resources at the same time without a renderer") {
	SafeNumeric<int> lost;
	ErrorDetector errors;

	WorkerThreadPool *pool = WorkerThreadPool::get_singleton();
	WorkerThreadPool::GroupID group = pool->add_native_group_task(&_create_and_free, &lost, TASK_COUNT, -1, true);
	// The threads wait for the main thread to answer what they ask, as in a game that loads while it runs.
	while (!pool->is_group_task_completed(group)) {
		RenderingServer::get_singleton()->sync();
	}
	pool->wait_for_group_task_completion(group);
	RenderingServer::get_singleton()->sync();

	CHECK_MESSAGE(lost.get() == 0, "Every thread must find the resources it made.");
	CHECK_FALSE_MESSAGE(errors.has_error, "Nothing may report a missing or uninitialized resource.");
}

} // namespace TestHeadlessResourceThreads
