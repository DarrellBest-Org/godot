class_name AaaPerceptionTarget
extends Node3D
## What a creature can see or hear. Place on or under an actor or prop: `AaaPerceiver` casts sight rays to local
## `sample_offsets` (metres) and scales notice rate by `illumination` (0 dark to 1 brightly lit; default 1). Call
## `emit_noise(loudness_db, tag)` to post a budgeted sound stimulus through `AaaPerceptionManager`.

const GROUP := &"aaa_perception_target"
const MANAGER_GROUP := &"aaa_perception_manager"

@export var enabled := true
@export var tag := &"target"
## Reported brightness in [0, 1] (0 dark, 1 brightly lit). Override `get_illumination()` for dynamic sampling.
@export_range(0.0, 1.0, 0.01) var illumination := 1.0
## Sample points in local metres for partial visibility (default: knees, chest, head and shoulders).
@export var sample_offsets := PackedVector3Array([
	Vector3(0.0, 0.4, 0.0), Vector3(0.0, 1.0, 0.0), Vector3(0.0, 1.6, 0.0),
	Vector3(-0.25, 1.0, 0.0), Vector3(0.25, 1.0, 0.0),
]):
	set(value):
		sample_offsets = value
		_recompute_bounds()
## Optional collider belonging to this target (defaults to parent when it is a CollisionObject3D).
@export var collider_root: NodePath

var _owner_body: CollisionObject3D = null
var _center_offset := Vector3(0.0, 1.0, 0.0)
var _max_offset_m := 1.6
var _manager: Node = null


func _init() -> void:
	_recompute_bounds()


func _enter_tree() -> void:
	add_to_group(GROUP)
	_bind_manager()


func _ready() -> void:
	_owner_body = (get_node_or_null(collider_root) as CollisionObject3D if not collider_root.is_empty()
			else get_parent() as CollisionObject3D)
	_recompute_bounds()


func _exit_tree() -> void:
	if _manager != null and is_instance_valid(_manager):
		_manager.call(&"unregister_target", self)
	_manager = null


func get_illumination() -> float:
	return clampf(illumination, 0.0, 1.0)


func sample_count() -> int:
	return maxi(sample_offsets.size(), 1)


func sample_world_position(index: int) -> Vector3:
	return global_position if sample_offsets.is_empty() else global_transform * sample_offsets[index]


func sample_center_world() -> Vector3:
	return global_position if sample_offsets.is_empty() else global_transform * _center_offset


func bounding_radius_m() -> float:
	if _max_offset_m <= 0.0:
		return 0.0
	var b := global_basis
	return _max_offset_m * maxf(b.x.length(), maxf(b.y.length(), b.z.length()))


func owns_collider(col: Object) -> bool:
	if not is_instance_valid(col):
		return false
	if col == self:
		return true
	if is_instance_valid(_owner_body) and col == _owner_body:
		return true
	return col is Node and is_ancestor_of(col as Node)


## Submits a budgeted noise event (dB at 1 m) at `at` (defaults to this target's world position).
func emit_noise(loudness_db: float, noise_tag: StringName = &"noise", at: Vector3 = Vector3.INF) -> bool:
	if _manager == null or not is_instance_valid(_manager):
		_bind_manager()
	return _manager != null and bool(_manager.call(
			&"emit_noise", global_position if at == Vector3.INF else at, loudness_db, noise_tag, self))


func _bind_manager() -> void:
	if is_inside_tree():
		var mgr := get_tree().get_first_node_in_group(MANAGER_GROUP)
		if mgr != null and mgr != _manager:
			_manager = mgr
			_manager.call(&"register_target", self)


func _recompute_bounds() -> void:
	var sum := Vector3.ZERO
	var max_len := 0.0
	for p in sample_offsets:
		sum += p
		max_len = maxf(max_len, p.length())
	_center_offset = Vector3.ZERO if sample_offsets.is_empty() else sum / float(sample_offsets.size())
	_max_offset_m = max_len
