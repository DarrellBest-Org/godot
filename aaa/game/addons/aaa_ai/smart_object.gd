class_name AaaSmartObject
extends Node3D
## World object advertising AI interaction slots (`sit`, `hide`, `search`, `repair`, or game-defined tags).
##
## Slot layouts can be shared across many instances via one `AaaSmartObject.Kind` record (`kind`), defined implicitly
## as a single identity slot using object-wide `tags` (zero per-instance slot allocations), or authored per instance
## via `add_slot()`. Idle cost is zero: no `_process` or `_physics_process`, and transform notifications stay off until
## registered in an `AaaSmartObjectIndex`.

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

## Optional shared template describing this object's local slot poses and tags (one `Kind` shared by many objects).
var kind: Kind = null

var _local_kind: Kind = null
var _disabled_slots := PackedByteArray()
var _index_id: int = 0
var _index_obj_id: int = -1


## Shared template record describing one kind of smart object (poses in metres, `-Z` forward, plus tags and metadata).
class Kind extends RefCounted:
	var tags: PackedStringArray = PackedStringArray()
	var _poses: Array[Transform3D] = []
	var _enter_poses: Array[Transform3D] = []
	var _exit_poses: Array[Transform3D] = []
	var _slot_tags: Array[PackedStringArray] = []
	var _slot_meta: Dictionary = {}

	func add_slot(
		pose: Transform3D = Transform3D.IDENTITY,
		slot_tags: PackedStringArray = PackedStringArray(),
		enter_pose: Variant = null,
		exit_pose: Variant = null,
		metadata: Dictionary = {},
	) -> int:
		var ep: Transform3D = (enter_pose as Transform3D) if enter_pose is Transform3D else pose
		var xp: Transform3D = (exit_pose as Transform3D) if exit_pose is Transform3D else ep
		var idx := _poses.size()
		_poses.append(pose)
		_enter_poses.append(ep)
		_exit_poses.append(xp)
		_slot_tags.append(slot_tags.duplicate())
		if not metadata.is_empty():
			_slot_meta[idx] = metadata.duplicate(true)
		return idx

	func slot_count() -> int:
		return _poses.size() if not _poses.is_empty() else 1

	func slot_pose(index: int) -> Transform3D:
		return _poses[index] if index >= 0 and index < _poses.size() else Transform3D.IDENTITY

	func slot_enter_pose(index: int) -> Transform3D:
		return _enter_poses[index] if index >= 0 and index < _enter_poses.size() else Transform3D.IDENTITY

	func slot_exit_pose(index: int) -> Transform3D:
		return _exit_poses[index] if index >= 0 and index < _exit_poses.size() else Transform3D.IDENTITY

	func slot_metadata(index: int) -> Dictionary:
		return (_slot_meta[index] as Dictionary) if _slot_meta.has(index) else {}

	func effective_tags(index: int, extra_tags: PackedStringArray = PackedStringArray()) -> PackedStringArray:
		var st := _slot_tags[index] if index >= 0 and index < _slot_tags.size() else PackedStringArray()
		if extra_tags.is_empty() and st.is_empty():
			return tags
		var out := PackedStringArray()
		for tag in extra_tags:
			if not tag.is_empty() and not out.has(tag):
				out.append(tag)
		for tag in tags:
			if not tag.is_empty() and not out.has(tag):
				out.append(tag)
		for tag in st:
			if not tag.is_empty() and not out.has(tag):
				out.append(tag)
		return out


## Adds a bespoke local-space slot on this instance (`enter_pose` defaults to `pose`; `exit_pose` to `enter_pose`).
func add_slot(
	pose: Transform3D = Transform3D.IDENTITY,
	slot_tags: PackedStringArray = PackedStringArray(),
	enter_pose: Variant = null,
	exit_pose: Variant = null,
	metadata: Dictionary = {},
) -> int:
	# The first explicit slot reuses the identity slot. Further slots need room in the index.
	if _local_kind != null and _index_id != 0 and is_instance_id_valid(_index_id):
		if not bool(instance_from_id(_index_id).call(&"_can_allocate_slots", 1)):
			return -1
	if _local_kind == null:
		_local_kind = Kind.new()
	var idx := _local_kind.add_slot(pose, slot_tags, enter_pose, exit_pose, metadata)
	_notify_index(&"_on_object_slot_added", idx)
	return idx


func slot_count() -> int:
	if _local_kind != null:
		return _local_kind.slot_count()
	if kind != null:
		return kind.slot_count()
	return 0


## Effective slot count when registered (at least 1 implicit identity slot when no explicit slots or `kind` are set).
func effective_slot_count() -> int:
	var n := slot_count()
	return n if n > 0 else 1


func slot_pose(index: int) -> Transform3D:
	if _local_kind != null:
		return _local_kind.slot_pose(index)
	if kind != null:
		return kind.slot_pose(index)
	return Transform3D.IDENTITY


func slot_enter_pose(index: int) -> Transform3D:
	if _local_kind != null:
		return _local_kind.slot_enter_pose(index)
	if kind != null:
		return kind.slot_enter_pose(index)
	return Transform3D.IDENTITY


func slot_exit_pose(index: int) -> Transform3D:
	if _local_kind != null:
		return _local_kind.slot_exit_pose(index)
	if kind != null:
		return kind.slot_exit_pose(index)
	return Transform3D.IDENTITY


func slot_metadata(index: int) -> Dictionary:
	if _local_kind != null:
		return _local_kind.slot_metadata(index)
	if kind != null:
		return kind.slot_metadata(index)
	return {}


func set_slot_enabled(index: int, is_enabled: bool) -> void:
	if index < 0 or index >= effective_slot_count():
		return
	var was_enabled := index >= _disabled_slots.size() or _disabled_slots[index] == 0
	if was_enabled == is_enabled:
		return
	if not is_enabled and index >= _disabled_slots.size():
		_disabled_slots.resize(index + 1)
	if index < _disabled_slots.size():
		_disabled_slots[index] = 0 if is_enabled else 1
	_notify_index(&"_on_object_enabled_changed")


func is_slot_enabled(index: int) -> bool:
	if not enabled or index < 0 or index >= effective_slot_count():
		return false
	return index >= _disabled_slots.size() or _disabled_slots[index] == 0


## Deduplicated union of object-level `tags`, shared `kind.tags`, and slot `index`'s own `tags`.
func effective_tags(index: int) -> PackedStringArray:
	if _local_kind != null:
		return _local_kind.effective_tags(index, tags)
	if kind != null:
		return kind.effective_tags(index, tags)
	return tags


func world_transform() -> Transform3D:
	return global_transform if is_inside_tree() else transform


func world_pose(index: int) -> Transform3D:
	return world_transform() * slot_pose(index)


func world_enter_pose(index: int) -> Transform3D:
	return world_transform() * slot_enter_pose(index)


func world_exit_pose(index: int) -> Transform3D:
	return world_transform() * slot_exit_pose(index)


func _notification(what: int) -> void:
	if _index_id == 0:
		return
	if what == NOTIFICATION_TRANSFORM_CHANGED or what == NOTIFICATION_LOCAL_TRANSFORM_CHANGED:
		_notify_index(&"_mark_object_dirty")
	elif what == NOTIFICATION_ENTER_TREE:
		_notify_index(&"_on_object_enter_tree")
	elif what == NOTIFICATION_EXIT_TREE:
		_notify_index(&"_on_object_exit_tree")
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
