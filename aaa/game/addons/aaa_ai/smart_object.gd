class_name AaaSmartObject
extends Node3D
## World object advertising AI interaction slots (`sit`, `hide`, `search`, `repair`, or game-defined tags).
##
## Each slot holds local-space interaction, enter and exit poses (`Transform3D`, metres, `-Z` forward), per-slot tags
## merged with object-wide `tags`, an `enabled` switch and optional game metadata. Idle cost is zero: no `_process` or
## `_physics_process`, and transform notifications stay off until registered in an `AaaSmartObjectIndex`.

const TAG_SIT := "sit"
const TAG_HIDE := "hide"
const TAG_SEARCH := "search"
const TAG_REPAIR := "repair"

@export var tags: PackedStringArray = PackedStringArray():
	set(value):
		tags = value
		_notify_index(&"_on_object_tags_changed")

@export var enabled: bool = true:
	set(value):
		if enabled == value:
			return
		enabled = value
		_notify_index(&"_on_object_enabled_changed")

var _slots: Array[Slot] = []
var _index_id: int = 0
var _index_obj_id: int = -1


## One interaction slot in this object's local space.
class Slot extends RefCounted:
	var tags: PackedStringArray = PackedStringArray()
	var pose: Transform3D = Transform3D.IDENTITY
	var enter_pose: Transform3D = Transform3D.IDENTITY
	var exit_pose: Transform3D = Transform3D.IDENTITY
	var enabled: bool = true
	var metadata: Dictionary = {}


## Adds a local-space slot and returns its local index (`enter_pose` defaults to `pose`; `exit_pose` to `enter_pose`).
func add_slot(
	pose: Transform3D = Transform3D.IDENTITY,
	slot_tags: PackedStringArray = PackedStringArray(),
	enter_pose: Variant = null,
	exit_pose: Variant = null,
	metadata: Dictionary = {},
) -> int:
	var slot := Slot.new()
	slot.pose = pose
	slot.enter_pose = enter_pose as Transform3D if enter_pose is Transform3D else pose
	slot.exit_pose = exit_pose as Transform3D if exit_pose is Transform3D else slot.enter_pose
	slot.tags = slot_tags.duplicate()
	slot.metadata = metadata.duplicate(true)
	var idx := _slots.size()
	_slots.append(slot)
	_notify_index(&"_on_object_slot_added", idx)
	return idx


func slot_count() -> int:
	return _slots.size()


func get_slot(index: int) -> Slot:
	return _slots[index] if index >= 0 and index < _slots.size() else null


func set_slot_enabled(index: int, is_enabled: bool) -> void:
	if index < 0 or index >= _slots.size() or _slots[index].enabled == is_enabled:
		return
	_slots[index].enabled = is_enabled
	_notify_index(&"_on_object_enabled_changed")


func is_slot_enabled(index: int) -> bool:
	return enabled and index >= 0 and index < _slots.size() and _slots[index].enabled


## Deduplicated union of object-level `tags` and slot `index`'s own `tags`, preserving order.
func effective_tags(index: int) -> PackedStringArray:
	var out := PackedStringArray()
	for tag in tags:
		if not tag.is_empty() and not out.has(tag):
			out.append(tag)
	if index >= 0 and index < _slots.size():
		for tag in _slots[index].tags:
			if not tag.is_empty() and not out.has(tag):
				out.append(tag)
	return out


func world_transform() -> Transform3D:
	return global_transform if is_inside_tree() else transform


func world_pose(index: int) -> Transform3D:
	return world_transform() * _slots[index].pose if index >= 0 and index < _slots.size() else world_transform()


func world_enter_pose(index: int) -> Transform3D:
	return world_transform() * _slots[index].enter_pose if index >= 0 and index < _slots.size() else world_transform()


func world_exit_pose(index: int) -> Transform3D:
	return world_transform() * _slots[index].exit_pose if index >= 0 and index < _slots.size() else world_transform()


func _notification(what: int) -> void:
	if _index_id == 0:
		return
	if what == NOTIFICATION_TRANSFORM_CHANGED or what == NOTIFICATION_ENTER_TREE or what == NOTIFICATION_EXIT_TREE:
		_notify_index(&"_mark_object_dirty")
	elif what == NOTIFICATION_LOCAL_TRANSFORM_CHANGED and not is_inside_tree():
		_notify_index(&"_mark_object_dirty")
	elif what == NOTIFICATION_PREDELETE:
		var idx_id := _index_id
		var oid := _index_obj_id
		_index_id = 0
		_index_obj_id = -1
		if idx_id != 0 and is_instance_id_valid(idx_id):
			var idx := instance_from_id(idx_id)
			if idx != null:
				idx.call(&"_on_object_predelete", oid)


func _attach_index(index_id: int, obj_id: int) -> void:
	_index_id = index_id
	_index_obj_id = obj_id
	set_notify_transform(true)
	set_notify_local_transform(true)


func _detach_index(index_id: int) -> void:
	if _index_id != index_id:
		return
	_index_id = 0
	_index_obj_id = -1
	set_notify_transform(false)
	set_notify_local_transform(false)


func _notify_index(method: StringName, extra: Variant = null) -> void:
	if _index_id == 0 or not is_instance_id_valid(_index_id):
		return
	var idx := instance_from_id(_index_id)
	if idx == null:
		return
	if extra == null:
		idx.call(method, _index_obj_id)
	else:
		idx.call(method, _index_obj_id, extra)
