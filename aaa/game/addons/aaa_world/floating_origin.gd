class_name AaaFloatingOrigin
extends Node
## Keeps the scene near (0, 0, 0). When `focus` is more than `threshold` metres out, everything is moved back by the
## same whole number of `snap` metres in one physics tick, so 32-bit coordinates stay as fine as they are at the origin
## however far out the world is. `offset` says how far, in 64 bits: world position = scene position + offset.
##
## What moves: the Node3D children of `world_root` (default: this node's parent), which itself stays put. A plain,
## scriptless Node3D at the identity is taken for a folder and its children are moved instead, or a body inside it would
## keep a large local position; so is any node in the group `aaa_origin_folder`. `top_level` nodes below a moved
## one move too. Not moved: nodes in the group `aaa_origin_fixed` (a sky dome) and viewports with a world of their own. A
## node with a method `aaa_origin_shifted(offset: PackedFloat64Array)` places itself (AaaWorldStreamer does,
## and leaves tiles out of sight for the next frames: keep `threshold` long enough for that, see there).
##
## A node that has not moved since the last shift is placed from its remembered 64-bit position, so it does not wander
## by a rounding error at every shift.
##
## Positions held anywhere else (a path being walked, a shader's world position, particles in world space, navigation
## targets) are the game's to correct: connect `shifted`.

## `shift` was subtracted from every scene position; `new_offset` is `offset` after it.
signal shifted(shift: Vector3, new_offset: PackedFloat64Array)

const FOLDER_GROUP := &"aaa_origin_folder"
const FIXED_GROUP := &"aaa_origin_fixed"
const HOOK := &"aaa_origin_shifted"

@export var focus: Node3D  ## Default: the viewport's current camera.
@export var world_root: Node
@export_range(16.0, 16384.0, 1.0, "or_greater", "suffix:m") var threshold := 2048.0
@export_range(1.0, 1024.0, 1.0, "or_greater", "suffix:m") var snap := 1.0
@export var shift_height := false  ## Move y too (space, very tall worlds).
@export var enabled := true

var offset := PackedFloat64Array([0.0, 0.0, 0.0])
var shift_count := 0
var last_shift_ms := 0.0
var worst_shift_ms := 0.0

var _anchors := {}  # instance id -> [scene position it was given, world x, y, z]


## In the physics tick, where the bodies' last step has reached the nodes and the next has not begun.
func _physics_process(_delta: float) -> void:
	if not enabled:
		return
	var node := focus if is_instance_valid(focus) else get_viewport().get_camera_3d()
	if node == null or not node.is_inside_tree():
		return
	var at := node.global_position
	if not shift_height:
		at.y = 0.0
	if at.length() > threshold:
		shift_by(at)


## Scene position -> world position (x, y, z in 64 bits).
func to_world(at: Vector3) -> PackedFloat64Array:
	return PackedFloat64Array([at.x + offset[0], at.y + offset[1], at.z + offset[2]])


## World position -> scene position.
func to_scene(x: float, y: float, z: float) -> Vector3:
	return Vector3(x - offset[0], y - offset[1], z - offset[2])


## Moves the origin by `by`, rounded to `snap`. Call it from `_physics_process` or before the world starts.
func shift_by(by: Vector3) -> void:
	var shift := by.snapped(Vector3.ONE * snap)
	if shift.is_zero_approx():
		return
	var began := Time.get_ticks_usec()
	var old := offset.duplicate()
	for axis in 3:
		offset[axis] += shift[axis]
	var moved: Array[Node3D] = []
	var hooked: Array[Node] = []
	var root := world_root if world_root != null else get_parent()
	for child in root.get_children():
		_collect(child, moved, hooked)
	var anchors := {}
	for node in moved:
		var at := node.global_position
		var anchor: Array = _anchors.get(node.get_instance_id(), [])
		var world: Array[float] = [at.x + old[0], at.y + old[1], at.z + old[2]]
		if not anchor.is_empty() and anchor[0] == at:
			world = [anchor[1], anchor[2], anchor[3]]
		var bodies: Array[Node] = node.find_children("*", "PhysicsBody3D", true, false)
		bodies.append(node)
		var platforms := release_platforms(bodies)
		node.global_position = to_scene(world[0], world[1], world[2])
		anchors[node.get_instance_id()] = [node.global_position, world[0], world[1], world[2]]
		teleport_kinematic(bodies, platforms)
		if node.is_physics_interpolated_and_enabled():
			node.reset_physics_interpolation()
	_anchors = anchors
	for node in hooked:
		node.call(HOOK, offset.duplicate())
	shift_count += 1
	last_shift_ms = (Time.get_ticks_usec() - began) / 1000.0
	worst_shift_ms = maxf(worst_shift_ms, last_shift_ms)
	shifted.emit(shift, offset.duplicate())


## Call before moving nodes: an AnimatableBody3D with `sync_to_physics` undoes any move of its node, and does not follow
## its parent. Returns those it released, for `teleport_kinematic` to take back.
static func release_platforms(nodes: Array[Node]) -> Array[AnimatableBody3D]:
	var released: Array[AnimatableBody3D] = []
	for node in nodes:
		var platform := node as AnimatableBody3D
		if platform != null and platform.sync_to_physics:
			platform.sync_to_physics = false
			released.append(platform)
	return released


## Call after moving nodes: puts kinematic bodies (characters, moving platforms) at their nodes' places at once. The
## physics server otherwise takes them there during the next step, and what stands on them falls through that step.
static func teleport_kinematic(nodes: Array[Node], released: Array[AnimatableBody3D]) -> void:
	for node in nodes:
		var body := node as PhysicsBody3D
		if body == null or not body.is_inside_tree():
			continue
		var rid := body.get_rid()
		if PhysicsServer3D.body_get_mode(rid) != PhysicsServer3D.BODY_MODE_KINEMATIC:
			continue
		PhysicsServer3D.body_set_mode(rid, PhysicsServer3D.BODY_MODE_STATIC)
		PhysicsServer3D.body_set_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM, body.global_transform)
		PhysicsServer3D.body_set_mode(rid, PhysicsServer3D.BODY_MODE_KINEMATIC)
		PhysicsServer3D.body_set_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM, body.global_transform)
	for platform in released:
		platform.sync_to_physics = true


func _collect(node: Node, moved: Array[Node3D], hooked: Array[Node]) -> void:
	if node.is_in_group(FIXED_GROUP):
		return
	if node.has_method(HOOK):
		hooked.append(node)
		return
	var viewport := node as SubViewport
	if viewport != null and (viewport.own_world_3d or viewport.world_3d != null):
		return
	var spatial := node as Node3D
	if spatial == null or _is_folder(spatial):
		for child in node.get_children():
			_collect(child, moved, hooked)
		return
	moved.append(spatial)
	for below: Node3D in spatial.find_children("*", "Node3D", true, false):
		if below.top_level:
			moved.append(below)


static func _is_folder(node: Node3D) -> bool:
	if node.is_in_group(FOLDER_GROUP):
		return true
	return (
		node.get_class() == "Node3D"
		and node.get_script() == null
		and not node.top_level
		and node.get_child_count() > 0
		and node.global_transform == Transform3D.IDENTITY
	)
