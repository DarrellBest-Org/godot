/**************************************************************************/
/*  pipeline_compilation_pool.cpp                                           */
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

#include "pipeline_compilation_pool.h"

#include "core/config/project_settings.h"
#include "core/object/worker_thread_pool.h"
#include "core/os/os.h"

SafeNumeric<uint32_t> PipelineCompilationPool::needed;

static int _get_thread_count() {
	if (WorkerThreadPool::get_singleton()->get_thread_count() == 0) {
		// Threads are not available, pipelines are built by the caller.
		return 0;
	}

	int max_threads = GLOBAL_GET("rendering/rendering_device/pipeline_compilation/max_threads");
	return max_threads > 0 ? max_threads : MIN(OS::get_singleton()->get_default_thread_pool_size(), 8);
}

static float _get_background_ratio() {
	int max_background_threads = GLOBAL_GET("rendering/rendering_device/pipeline_compilation/max_background_threads");
	int thread_count = _get_thread_count();
	if (max_background_threads <= 0 || max_background_threads >= thread_count) {
		return 1.0;
	}
	return (max_background_threads + 0.5) / thread_count; // Rounded down by the pool.
}

WorkerThreadPool *PipelineCompilationPool::get() {
	// Pipelines nobody waits for never use every thread, so one stays free for those that are needed right away.
	static WorkerThreadPool *pool = WorkerThreadPool::get_named_pool(SNAME("PipelineCompilation"), _get_thread_count(), _get_background_ratio());
	return pool;
}
