/**************************************************************************/
/*  pipeline_hash_map_rd.h                                                */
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

#include "core/object/worker_thread_pool.h"
#include "core/os/mutex.h"
#include "core/os/os.h"
#include "core/os/thread.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"
#include "core/templates/local_vector.h"
#include "core/templates/rb_map.h"
#include "core/templates/rb_set.h"
#include "core/templates/rid.h"
#include "core/templates/safe_refcount.h"
#include "core/templates/vector.h"
#include "servers/rendering/renderer_rd/pipeline_compilation_pool.h"
#include "servers/rendering/rendering_device.h"
#include "servers/rendering/rendering_server_enums.h"

#define PRINT_PIPELINE_COMPILATION_KEYS 0

template <typename Key, typename CreationClass, typename CreationFunction>
class PipelineHashMapRD {
private:
	CreationClass *creation_object = nullptr;
	CreationFunction creation_function = nullptr;
	Mutex *compilations_mutex = nullptr;
	uint32_t *compilations = nullptr;
	RBMap<uint32_t, RID> hash_map;
	LocalVector<Pair<uint32_t, RID>> compiled_queue;
	Mutex compiled_queue_mutex;
	RBSet<uint32_t> compilation_set;
	HashSet<uint32_t> specialized_set; // Those of the pipelines asked for that are not ubershaders.
	struct CompilationTask {
		WorkerThreadPool::TaskID id = WorkerThreadPool::INVALID_TASK_ID;
		bool needed = false; // Counted by PipelineCompilationPool until it has run or is canceled.
	};

	HashMap<uint32_t, CompilationTask> compilation_tasks;
	Mutex local_mutex;

	// Tells this map's present contents from what any map held before: every map, and every map that was cleared, has its own.
	static inline SafeNumeric<uint64_t> last_generation;
	SafeNumeric<uint64_t> generation = SafeNumeric<uint64_t>(last_generation.increment());

	void _create_pipeline(Key p_key) {
		if (RD::get_singleton()->are_pipelines_stopped()) {
			return; // The engine closes, nothing will be drawn with it.
		}
		(creation_object->*creation_function)(p_key);
	}

	void _create_needed_pipeline(Key p_key) {
		_create_pipeline(p_key);
		PipelineCompilationPool::remove_needed();
	}

	bool _add_new_pipelines_to_map() {
		thread_local Vector<uint32_t> hashes_added;
		hashes_added.clear();

		{
			MutexLock lock(compiled_queue_mutex);
			for (const Pair<uint32_t, RID> &pair : compiled_queue) {
				hash_map[pair.first] = pair.second;
				hashes_added.push_back(pair.first);
			}

			compiled_queue.clear();
		}

		{
			MutexLock local_lock(local_mutex);
			for (uint32_t hash : hashes_added) {
				typename HashMap<uint32_t, CompilationTask>::Iterator task_it = compilation_tasks.find(hash);
				if (task_it != compilation_tasks.end()) {
					compilation_tasks.remove(task_it);
				}
			}
		}

		return !hashes_added.is_empty();
	}

	// Those nobody has started to compile are not compiled any more.
	void _wait_for_all_pipelines() {
		thread_local LocalVector<CompilationTask> tasks_to_wait;
		tasks_to_wait.clear();
		{
			MutexLock local_lock(local_mutex);
			for (const KeyValue<uint32_t, CompilationTask> &key_value : compilation_tasks) {
				tasks_to_wait.push_back(key_value.value);
			}
			// A task that made no pipeline would stay here otherwise, and can't be waited for a second time.
			compilation_tasks.clear();
		}

		for (const CompilationTask &task : tasks_to_wait) {
			if (PipelineCompilationPool::get()->try_cancel_task(task.id)) {
				if (task.needed) {
					PipelineCompilationPool::remove_needed();
				}
				continue;
			}
			PipelineCompilationPool::get()->wait_for_task_completion(task.id);
		}
	}

public:
	void add_compiled_pipeline(uint32_t p_hash, RID p_pipeline) {
		compiled_queue_mutex.lock();
		compiled_queue.push_back({ p_hash, p_pipeline });
		compiled_queue_mutex.unlock();
	}

	// Start compilation of a pipeline ahead of time in the background. Returns true if the compilation was started, false if it wasn't required. Source is only used for collecting statistics.
	void compile_pipeline(const Key &p_key, uint32_t p_key_hash, RSE::PipelineSource p_source, bool p_high_priority) {
		DEV_ASSERT((creation_object != nullptr) && (creation_function != nullptr) && "Creation object and function was not set before attempting to compile a pipeline.");

		MutexLock local_lock(local_mutex);
		if (compilation_set.has(p_key_hash)) {
			// Check if the pipeline was already submitted.
			return;
		}

		// Record the pipeline as submitted, a task can't be started for it again.
		compilation_set.insert(p_key_hash);
		if (!p_key.ubershader) {
			specialized_set.insert(p_key_hash);
		}

		if (compilations_mutex != nullptr) {
			MutexLock compilations_lock(*compilations_mutex);
			compilations[p_source]++;
		}

#if PRINT_PIPELINE_COMPILATION_KEYS
		String source_name = "UNKNOWN";
		switch (p_source) {
			case RSE::PIPELINE_SOURCE_CANVAS:
				source_name = "CANVAS";
				break;
			case RSE::PIPELINE_SOURCE_MESH:
				source_name = "MESH";
				break;
			case RSE::PIPELINE_SOURCE_SURFACE:
				source_name = "SURFACE";
				break;
			case RSE::PIPELINE_SOURCE_DRAW:
				source_name = "DRAW";
				break;
			case RSE::PIPELINE_SOURCE_SPECIALIZATION:
				source_name = "SPECIALIZATION";
				break;
		}

		print_line("HASH:", p_key_hash, "SOURCE:", source_name);
#endif

		// Queue a background compilation task.
		if (p_high_priority) {
			PipelineCompilationPool::add_needed();
		}
		WorkerThreadPool::TaskID task_id = PipelineCompilationPool::get()->add_template_task(this, p_high_priority ? &PipelineHashMapRD::_create_needed_pipeline : &PipelineHashMapRD::_create_pipeline, p_key, p_high_priority, "PipelineCompilation");
		compilation_tasks.insert(p_key_hash, CompilationTask{ task_id, p_high_priority });
	}

	void wait_for_pipeline(uint32_t p_key_hash) {
		CompilationTask task_to_wait;

		{
			MutexLock local_lock(local_mutex);
			if (!compilation_set.has(p_key_hash)) {
				// The pipeline was never submitted, we can't wait for it.
				return;
			}

			typename HashMap<uint32_t, CompilationTask>::Iterator task_it = compilation_tasks.find(p_key_hash);
			if (task_it != compilation_tasks.end()) {
				// Wait for and remove the compilation task if it exists.
				task_to_wait = task_it->value;
				compilation_tasks.remove(task_it);
			}
		}

		if (task_to_wait.id == WorkerThreadPool::INVALID_TASK_ID) {
			return;
		}

		PipelineCompilationPool::get()->expedite_task(task_to_wait.id);
		if (!Thread::is_main_thread()) {
			// The engine can begin to close meanwhile, and the main thread waits for this one then. The driver may need many seconds more.
			while (!PipelineCompilationPool::get()->is_task_completed(task_to_wait.id)) {
				if (RD::get_singleton()->are_pipelines_stopped()) {
					MutexLock local_lock(local_mutex);
					compilation_tasks.insert(p_key_hash, task_to_wait);
					return;
				}
				OS::get_singleton()->delay_usec(200);
			}
		}
		PipelineCompilationPool::get()->wait_for_task_completion(task_to_wait.id);
	}

	// Retrieve a pipeline. It'll return an empty pipeline if it's not available yet, but it'll be guaranteed to succeed if 'wait for compilation' is true and stall as necessary. Source is just an optional number to aid debugging.
	RID get_pipeline(const Key &p_key, uint32_t p_key_hash, bool p_wait_for_compilation, RSE::PipelineSource p_source) {
		RBMap<uint32_t, RID>::Element *e = hash_map.find(p_key_hash);

		if (e == nullptr) {
			// Check if there's any new pipelines that need to be added and try again. This method triggers a mutex lock.
			if (_add_new_pipelines_to_map()) {
				e = hash_map.find(p_key_hash);
			}
		}

		if (e == nullptr) {
			// Request compilation. The method will ignore the request if it's already being compiled.
			compile_pipeline(p_key, p_key_hash, p_source, p_wait_for_compilation);

			if (p_wait_for_compilation) {
				wait_for_pipeline(p_key_hash);
				_add_new_pipelines_to_map();

				e = hash_map.find(p_key_hash);
				if (e != nullptr) {
					return e->value();
				} else {
					// Pipeline could not be compiled due to an internal error. Store an empty RID so compilation is not attempted again.
					hash_map[p_key_hash] = RID();
					return RID();
				}
			} else {
				return RID();
			}
		} else {
			return e->value();
		}
	}

	// Whether a pipeline is there to draw with, without asking for it or taking in those that were just built. Several threads may ask at once, as long as
	// the one that uses the rest of this map waits for them.
	bool find_pipeline(uint32_t p_key_hash, RID &r_pipeline) const {
		const RBMap<uint32_t, RID>::Element *e = hash_map.find(p_key_hash);
		if (e == nullptr) {
			return false;
		}
		r_pipeline = e->value();
		return true;
	}

	// Delete all cached pipelines. Can stall if background compilation is in progress.
	void clear_pipelines() {
		_wait_for_all_pipelines();
		_add_new_pipelines_to_map();

		for (KeyValue<uint32_t, RID> entry : hash_map) {
			if (entry.value.is_valid()) {
				RD::get_singleton()->free_rid(entry.value);
			}
		}

		hash_map.clear();
		compilation_set.clear();
		specialized_set.clear();
		generation.set(last_generation.increment());
	}

	// Delete the pipelines that new default specialization constants replace. Ubershaders don't use them and stay, so drawing goes on without
	// waiting for anything. Nothing waits for pipelines that are still being compiled either: they stay unused until the shader is freed.
	void clear_specialized_pipelines() {
		_add_new_pipelines_to_map();

		MutexLock local_lock(local_mutex);
		LocalVector<uint32_t> cleared;
		for (uint32_t hash : specialized_set) {
			RBMap<uint32_t, RID>::Element *e = hash_map.find(hash);
			if (e == nullptr) {
				continue;
			}
			if (e->value().is_valid()) {
				RD::get_singleton()->free_rid(e->value());
			}
			hash_map.erase(e);
			compilation_set.erase(hash);
			cleared.push_back(hash);
		}
		for (uint32_t hash : cleared) {
			specialized_set.erase(hash);
		}
		generation.set(last_generation.increment());
	}

	// Changes when the pipelines are cleared, so whoever remembers having asked for some knows to ask again.
	uint64_t get_generation() const { return generation.get(); }

	// Set the external pipeline compilations array to increase the counters on every time a pipeline is compiled.
	void set_compilations(uint32_t *p_compilations, Mutex *p_compilations_mutex) {
		compilations = p_compilations;
		compilations_mutex = p_compilations_mutex;
	}

	void set_creation_object_and_function(CreationClass *p_creation_object, CreationFunction p_creation_function) {
		creation_object = p_creation_object;
		creation_function = p_creation_function;
	}

	PipelineHashMapRD() {}

	~PipelineHashMapRD() {
		clear_pipelines();
	}
};
