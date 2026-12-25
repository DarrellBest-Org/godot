/**************************************************************************/
/*  ref_counted.cpp                                                       */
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

#include "ref_counted.h"

#include "core/object/class_db.h"
#include "core/object/script_instance.h"

bool RefCounted::init_ref() {
	if (reference()) {
		if (!is_referenced() && refcount_init.unref()) {
			unreference(); // first referencing is already 1, so compensate for the ref above
		}

		return true;
	} else {
		return false;
	}
}

void RefCounted::deinit_ref() {
	// Somewhat unsafe since we're doing tests in sync, but it's probably fine
	// since this function is called from the creation thread, so nobody else should have access.

	// If this succeeds, refcount_init is 2 (or more).
	// This would be unexpected, since callers should already have consumed it, or never established it.
	// It's a little unsafe to bring it above 1, since it means init_ref must be called more than once,
	// but the alternative would be decrementing refcount instead, which is also unsafe since the object
	// might unexpectedly destruct early. Better to risk zombying than to risk a crash.
	if (!refcount_init.ref()) {
		// refcount_init already dead, must re-establish (expected).
		refcount_init.init(1);
	}
}

void RefCounted::_bind_methods() {
	ClassDB::bind_method(D_METHOD("init_ref"), &RefCounted::init_ref);
	ClassDB::bind_method(D_METHOD("reference"), &RefCounted::reference);
	ClassDB::bind_method(D_METHOD("unreference"), &RefCounted::unreference);
	ClassDB::bind_method(D_METHOD("get_reference_count"), &RefCounted::get_reference_count);
}

int RefCounted::get_reference_count() const {
	return refcount.get();
}

bool RefCounted::reference() {
	uint32_t rc_val = refcount.refval();
	if (rc_val == 0) {
		return false;
	}

	_notify_referenced(rc_val);
	return true;
}

void RefCounted::_notify_referenced(uint32_t p_refcount) {
	if (p_refcount <= 2 /* higher is not relevant */) {
		if (get_script_instance()) {
			get_script_instance()->refcount_incremented();
		}
		if (_get_extension() && _get_extension()->reference) {
			_get_extension()->reference(_get_extension_instance());
		}

		_instance_binding_reference(true);
	}
}

bool RefCounted::unreference() {
	dereference_count.increment();
	uint32_t rc_val = refcount.unrefval();
	bool die = rc_val == 0;

	if (rc_val <= 1 /* higher is not relevant */) {
		if (get_script_instance()) {
			bool script_ret = get_script_instance()->refcount_decremented();
			die = die && script_ret;
		}
		if (_get_extension() && _get_extension()->unreference) {
			_get_extension()->unreference(_get_extension_instance());
		}

		bool binding_ret = _instance_binding_reference(false);
		die = die && binding_ret;
	}

	dereference_count.decrement();

	// If we are going to be destroyed we need to ensure that no other thread
	// is still inside our critical section. If they are they might see
	// a (partially) destroyed Object for get_script_instance, _get_extension,
	// or _instance_binding_reference.
	if (die) {
		// It is unlikely that we will spin here for very long.
		// Only threads that see die == true will spin, which should only
		// ever be one. Only threads seeing rc_val == 1 and rc_val == 0
		// will do anything at all in the critical section.
		while (dereference_count.get()) {
			// Spin
		}
	}

	return die;
}

RefCounted::RefCounted() :
		Object(true) {
	_define_ancestry(AncestralClass::REF_COUNTED);
	refcount.init();
	refcount_init.init();
	dereference_count.set(0);
}

RefCounted *ObjectDB::_reference_instance(ObjectID p_instance_id) {
	const uint64_t id = p_instance_id;
	const uint32_t slot = id & OBJECTDB_SLOT_MAX_COUNT_MASK;
	const uint64_t validator = (id >> OBJECTDB_SLOT_MAX_COUNT_BITS) & OBJECTDB_VALIDATOR_MASK;

	ERR_FAIL_COND_V(slot >= slot_max, nullptr); // This should never happen unless RID is corrupted.

	RefCounted *object = nullptr;
	uint32_t rc_val = 0;

	spin_lock.lock();
	if (object_slots[slot].validator == validator && object_slots[slot].is_ref_counted) {
		// The object can't be freed before it is taken out of its slot, which needs the lock.
		object = static_cast<RefCounted *>(object_slots[slot].object);
		rc_val = object->refcount.refval();
	}
	spin_lock.unlock();

	if (rc_val == 0) {
		return nullptr; // Gone, or being deleted.
	}

	object->_notify_referenced(rc_val); // Not under the lock, because it runs code of scripts and extensions.
	return object;
}

Variant WeakRef::get_ref() const {
	if (ref.is_null()) {
		return Variant();
	}

	// Nothing, not a null object: scripts can tell those apart, in `match` or as a key.
	if (ref.is_ref_counted()) {
		const Ref<RefCounted> ref_counted = ObjectDB::get_ref<RefCounted>(ref);
		return ref_counted.is_valid() ? Variant(ref_counted) : Variant();
	}

	Object *object = ObjectDB::get_instance(ref);
	return object ? Variant(object) : Variant();
}

void WeakRef::set_obj(Object *p_object) {
	ref = p_object ? p_object->get_instance_id() : ObjectID();
}

void WeakRef::set_ref(const Ref<RefCounted> &p_ref) {
	ref = p_ref.is_valid() ? p_ref->get_instance_id() : ObjectID();
}

void WeakRef::_bind_methods() {
	ClassDB::bind_method(D_METHOD("get_ref"), &WeakRef::get_ref);
}
