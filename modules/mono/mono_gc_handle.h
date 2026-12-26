/**************************************************************************/
/*  mono_gc_handle.h                                                      */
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

#include "core/os/mutex.h"
#include "core/templates/safe_refcount.h"
#include "core/typedefs.h"

#ifdef DEBUG_ENABLED
#include "core/error/error_macros.h"
#endif

namespace gdmono {

enum class GCHandleType : char {
	NIL,
	STRONG_HANDLE,
	WEAK_HANDLE
};
}

extern "C" {
struct GCHandleIntPtr {
	void *value;

	_FORCE_INLINE_ bool operator==(const GCHandleIntPtr &p_other) { return value == p_other.value; }
	_FORCE_INLINE_ bool operator!=(const GCHandleIntPtr &p_other) { return value != p_other.value; }

	GCHandleIntPtr() = delete;
};
}

static_assert(sizeof(GCHandleIntPtr) == sizeof(void *));

// Manual release of the GC handle must be done when using this struct
struct MonoGCHandleData {
	GCHandleIntPtr handle = { nullptr };
	gdmono::GCHandleType type = gdmono::GCHandleType::NIL;

	_FORCE_INLINE_ bool is_released() const { return !handle.value; }
	_FORCE_INLINE_ bool is_weak() const { return type == gdmono::GCHandleType::WEAK_HANDLE; }
	_FORCE_INLINE_ GCHandleIntPtr get_intptr() const { return handle; }

	void release();

	static void free_gchandle(GCHandleIntPtr p_gchandle);

	void operator=(const MonoGCHandleData &p_other) {
#ifdef DEBUG_ENABLED
		CRASH_COND(!is_released());
#endif
		handle = p_other.handle;
		type = p_other.type;
	}

	MonoGCHandleData(const MonoGCHandleData &) = default;

	MonoGCHandleData() {}

	MonoGCHandleData(GCHandleIntPtr p_handle, gdmono::GCHandleType p_type) :
			handle(p_handle),
			type(p_type) {
	}
};

class RefCounted;

// The tie from a native object to its managed instance.
//
// The managed instance is found through a weak handle that is made once and freed with the native side only. Other threads can
// read its value and open it later, so it must never be freed or change while the object lives: .NET gives the place of a freed
// handle to the next one, and it would then lead to somebody else's object. Another managed instance goes into the same handle.
//
// Whether the native side keeps the managed instance alive is a strong handle beside it, which nobody else ever sees.
class MonoObjectHandle {
	// Held while calling the few managed functions that make, set and free handles. They take no lock of the engine and the
	// garbage collector doesn't wait for threads in native code, so this is always the last lock taken.
	mutable BinaryMutex mutex;
	GCHandleIntPtr weak = { nullptr };
	GCHandleIntPtr strong = { nullptr };
	// Which managed instance is tied, 0 if none. The instance knows its own number, so that one that is disposed late,
	// after another took its place, unties only itself.
	SafeNumeric<uint64_t> attachment;

	static SafeNumeric<uint64_t> last_attachment;

	void _release_strong();

public:
	_FORCE_INLINE_ bool is_attached() const { return attachment.get() != 0; }
	_FORCE_INLINE_ GCHandleIntPtr get_intptr() const { return is_attached() ? weak : GCHandleIntPtr{ nullptr }; }

	// Ties the target of a strong handle, and takes the handle over. If the owner is reference counted, the managed instance
	// must have its reference already.
	uint64_t attach(GCHandleIntPtr p_strong, const RefCounted *p_owner);
	// Ties the target of a weak handle, and takes the handle over. Only for the first managed instance.
	uint64_t attach_weak(GCHandleIntPtr p_weak);

	// Unties the managed instance with this number, if it's still the one that is tied.
	void detach(uint64_t p_attachment);
	void detach();

	// The managed instance has one reference to its owner. Keeps the instance alive as long as there are others.
	void update_strong(const RefCounted *p_owner);

	bool is_target_alive() const;

	// Frees the handles, when no other thread can use the native object anymore.
	void release();

	MonoObjectHandle() {}
	// Only for containers, which copy their elements when they are still empty.
	MonoObjectHandle(const MonoObjectHandle &p_other);
	void operator=(const MonoObjectHandle &p_other);
};
