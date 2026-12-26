/**************************************************************************/
/*  mono_gc_handle.cpp                                                    */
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

#include "mono_gc_handle.h"

#include "mono_gd/gd_mono.h"
#include "mono_gd/gd_mono_cache.h"

#include "core/object/ref_counted.h"

void MonoGCHandleData::release() {
#ifdef DEBUG_ENABLED
	CRASH_COND(handle.value && GDMono::get_singleton() == nullptr);
#endif

	if (handle.value && GDMonoCache::godot_api_cache_updated &&
			GDMono::get_singleton()->is_runtime_initialized()) {
		free_gchandle(handle);
		handle.value = nullptr;
	}
}
void MonoGCHandleData::free_gchandle(GCHandleIntPtr p_gchandle) {
	CRASH_COND(!GDMonoCache::godot_api_cache_updated);
	GDMonoCache::managed_callbacks.GCHandleBridge_FreeGCHandle(p_gchandle);
}

SafeNumeric<uint64_t> MonoObjectHandle::last_attachment;

static void _free_if_running(GCHandleIntPtr &r_handle) {
	MonoGCHandleData(r_handle, gdmono::GCHandleType::STRONG_HANDLE).release();
	r_handle.value = nullptr;
}

void MonoObjectHandle::_release_strong() {
	if (strong.value) {
		_free_if_running(strong);
	}
}

uint64_t MonoObjectHandle::attach(GCHandleIntPtr p_strong, const RefCounted *p_owner) {
	MutexLock lock(mutex);

	const uint64_t new_attachment = last_attachment.increment();
	GCHandleIntPtr new_weak = GDMonoCache::managed_callbacks.GCHandleBridge_AttachGodotObject(weak, p_strong, new_attachment);
	if (!new_weak.value) {
		_free_if_running(p_strong);
		ERR_FAIL_V(0);
	}

	weak = new_weak;
	_release_strong();
	// A reference let go before now didn't find an instance to let go of, so look at the count here.
	if (p_owner && p_owner->get_reference_count() <= 1) {
		_free_if_running(p_strong);
	}
	strong = p_strong;
	attachment.set(new_attachment);
	return new_attachment;
}

uint64_t MonoObjectHandle::attach_weak(GCHandleIntPtr p_weak) {
	MutexLock lock(mutex);

	CRASH_COND(weak.value);

	const uint64_t new_attachment = last_attachment.increment();
	weak = p_weak;
	attachment.set(new_attachment);
	return new_attachment;
}

void MonoObjectHandle::detach(uint64_t p_attachment) {
	MutexLock lock(mutex);

	if (p_attachment && attachment.get() == p_attachment) {
		attachment.set(0);
		_release_strong();
	}
}

void MonoObjectHandle::detach() {
	MutexLock lock(mutex);

	attachment.set(0);
	_release_strong();
}

void MonoObjectHandle::update_strong(const RefCounted *p_owner) {
	MutexLock lock(mutex);

	if (!is_attached()) {
		return;
	}

	// Threads don't come here in the order in which they changed the count, so go by what it is now.
	if (p_owner->get_reference_count() > 1) {
		if (!strong.value) {
			// Stays null if the managed instance was collected already.
			strong = GDMonoCache::managed_callbacks.GCHandleBridge_AllocStrongGCHandle(weak);
		}
	} else {
		_release_strong();
	}
}

bool MonoObjectHandle::is_target_alive() const {
	MutexLock lock(mutex);

	if (strong.value || !weak.value) {
		return strong.value;
	}
	GCHandleIntPtr probe = GDMonoCache::managed_callbacks.GCHandleBridge_AllocStrongGCHandle(weak);
	if (!probe.value) {
		return false;
	}
	_free_if_running(probe);
	return true;
}

void MonoObjectHandle::release() {
	MutexLock lock(mutex);

	attachment.set(0);
	_release_strong();
	if (weak.value) {
		_free_if_running(weak);
	}
}

MonoObjectHandle::MonoObjectHandle(const MonoObjectHandle &p_other) {
	CRASH_COND(p_other.weak.value);
}

void MonoObjectHandle::operator=(const MonoObjectHandle &p_other) {
	CRASH_COND(weak.value || p_other.weak.value);
}
