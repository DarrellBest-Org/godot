class_name AaaCameraBrain
extends Node3D
## Gameplay camera director: selects the highest-priority available rig, blends with C1 continuity (no jumps in
## position or speed), resolves wall collisions in a single shape cast per frame, applies seeded shake, and drives
## a `Camera3D`.
##
## Costs zero CPU when idle or disabled (no autoload; `_process` and `_physics_process` are turned off when unused).
## Multiple `AaaCameraBrain` instances may run simultaneously with independent state. Signal emissions happen only
## after internal state updates complete, so listeners may safely register or unregister rigs during callbacks.

const FollowRig := preload("res://addons/aaa_camera/follow_rig.gd")
const OrbitRig := preload("res://addons/aaa_camera/orbit_rig.gd")
const WallAvoid := preload("res://addons/aaa_camera/wall_avoid.gd")
const CameraShake := preload("res://addons/aaa_camera/shake.gd")

const COAST_DECAY := 2.0

enum UpdateMode { IDLE, PHYSICS }

## Emitted after the live rig changes (either node may be null if none is available or the previous rig was freed).
signal active_rig_changed(previous_rig: Node3D, current_rig: Node3D)
## Emitted when a smooth blend begins toward `to_rig`.
signal blend_started(from_rig: Node3D, to_rig: Node3D, duration_s: float)
## Emitted when the active blend reaches `current_rig`.
signal blend_finished(current_rig: Node3D)

## Camera driven by this brain. If left null, the first direct `Camera3D` child is adopted on entering the tree.
@export var camera: Camera3D = null
## Enables or disables automatic updates; disabling stops `_process` and `_physics_process` immediately.
@export var enabled: bool = true:
	set(value):
		enabled = value
		_update_processing()
## When true, the caller drives updates via `step(dt)` and built-in frame callbacks remain disabled.
@export var manual_step: bool = false:
	set(value):
		manual_step = value
		_update_processing()
## Selects `_physics_process` (`PHYSICS`, default — safe for single- and multi-threaded 3D physics) or `_process`
## (`IDLE`, requires single-threaded physics when `wall_avoid_enabled` is true).
@export var update_mode: UpdateMode = UpdateMode.PHYSICS:
	set(value):
		update_mode = value
		_update_processing()
## Automatically registers direct child rig nodes as they enter or leave this node.
@export var auto_register_children: bool = true
## Enables single-shape-cast wall avoidance between the rig pivot and camera position.
@export var wall_avoid_enabled: bool = true
## Collision probe sphere radius in metres (must exceed camera near plane).
@export_range(0.05, 2.0, 0.01, "suffix:m") var wall_probe_radius: float = 0.22:
	set(value):
		if is_finite(value):
			wall_probe_radius = clampf(value, 0.05, 2.0)
			if wall_avoid != null:
				wall_avoid.probe_radius = wall_probe_radius
## Extra clearance subtracted along the cast direction on wall contact, in metres.
@export_range(0.0, 0.2, 0.005, "suffix:m") var wall_skin_width: float = 0.015:
	set(value):
		if is_finite(value):
			wall_skin_width = maxf(value, 0.0)
			if wall_avoid != null:
				wall_avoid.skin_width = wall_skin_width
## Exponential recovery rate (1/s) when pulling back out after a wall obstruction clears.
@export_range(0.0, 30.0, 0.5, "suffix:1/s") var wall_recover_speed: float = 8.0:
	set(value):
		if is_finite(value):
			wall_recover_speed = maxf(value, 0.0)
			if wall_avoid != null:
				wall_avoid.recover_speed = wall_recover_speed
## 3D physics collision mask queried by wall avoidance.
@export_flags_3d_physics var wall_collision_mask: int = 1:
	set(value):
		wall_collision_mask = value
		if wall_avoid != null:
			wall_avoid.collision_mask = wall_collision_mask
## Fallback blend duration in seconds when a custom rig does not expose `blend_duration`.
@export_range(0.0, 5.0, 0.01, "suffix:s") var default_blend_duration: float = 0.35
## Upper clamp on frame delta in seconds to guard against hitch or debugger spikes.
@export_range(0.01, 0.5, 0.01, "suffix:s") var max_delta_s: float = 0.1
## Deterministic seed for camera shake.
@export var shake_seed: int = 1:
	set(value):
		shake_seed = value
		if shake != null:
			shake.seed_value = shake_seed
## Global camera shake multiplier (0.0 disables shake completely).
@export_range(0.0, 4.0, 0.05) var shake_intensity_scale: float = 1.0:
	set(value):
		if is_finite(value):
			shake_intensity_scale = maxf(value, 0.0)
			if shake != null:
				shake.set_intensity_scale(shake_intensity_scale)
## Draws pivot, desired boom, resolved boom, and probe sphere wireframe; zero cost and zero nodes when false.
@export var debug_draw: bool = false:
	set(value):
		debug_draw = value
		if not debug_draw:
			_teardown_debug()

## Single-shape-cast wall avoidance helper.
var wall_avoid: WallAvoid = WallAvoid.new()
## Deterministic trauma-based shake helper.
var shake: CameraShake = CameraShake.new()
## Shape casts executed during the most recent `step()` call (0 or 1).
var last_frame_shape_casts: int = 0
## Most recent wall-avoidance pivot in world space.
var last_pivot: Vector3 = Vector3.ZERO
## Most recent unobstructed desired camera position in world space (including translational shake).
var last_desired_position: Vector3 = Vector3.ZERO
## Most recent resolved camera position in world space.
var last_resolved_position: Vector3 = Vector3.ZERO

var _rigs: Array[Node3D] = []
var _active_rig: Node3D = null
var _has_active_rig: bool = false
var _from_rig: Node3D = null
var _has_from_rig: bool = false
var _blend_active: bool = false
var _blend_elapsed: float = 0.0
var _blend_duration: float = 0.0
var _has_pose: bool = false
var _paused_dirty: bool = false
var _in_step: bool = false

var _out_pos: Vector3 = Vector3.ZERO
var _out_vel: Vector3 = Vector3.ZERO
var _out_rot: Quaternion = Quaternion.IDENTITY
var _out_ang_vel: Vector3 = Vector3.ZERO
var _out_pivot: Vector3 = Vector3.ZERO
var _out_pivot_vel: Vector3 = Vector3.ZERO
var _out_fov: float = 65.0
var _out_fov_vel: float = 0.0

var _coast_pos: Vector3 = Vector3.ZERO
var _coast_vel: Vector3 = Vector3.ZERO
var _coast_rot: Quaternion = Quaternion.IDENTITY
var _coast_ang_vel: Vector3 = Vector3.ZERO
var _coast_pivot: Vector3 = Vector3.ZERO
var _coast_pivot_vel: Vector3 = Vector3.ZERO
var _coast_fov: float = 65.0
var _coast_fov_vel: float = 0.0
var _coast_elapsed: float = 0.0

var _from_last_pos: Vector3 = Vector3.ZERO
var _from_last_vel: Vector3 = Vector3.ZERO
var _from_last_rot: Quaternion = Quaternion.IDENTITY
var _from_last_ang_vel: Vector3 = Vector3.ZERO
var _from_last_pivot: Vector3 = Vector3.ZERO
var _from_last_pivot_vel: Vector3 = Vector3.ZERO
var _from_last_fov: float = 65.0
var _from_last_fov_vel: float = 0.0

var _debug_node: MeshInstance3D = null
var _debug_mesh: ImmediateMesh = null
var _debug_mat: StandardMaterial3D = null


func _init() -> void:
	wall_avoid.probe_radius = wall_probe_radius
	wall_avoid.skin_width = wall_skin_width
	wall_avoid.recover_speed = wall_recover_speed
	wall_avoid.collision_mask = wall_collision_mask
	shake.seed_value = shake_seed
	shake.set_intensity_scale(shake_intensity_scale)


func _ready() -> void:
	if auto_register_children:
		if not child_entered_tree.is_connected(_on_child_entered):
			child_entered_tree.connect(_on_child_entered)
		if not child_exiting_tree.is_connected(_on_child_exiting):
			child_exiting_tree.connect(_on_child_exiting)
		refresh_child_rigs()
	_adopt_child_camera_if_needed()
	_update_processing()


func _notification(what: int) -> void:
	if what == NOTIFICATION_ENTER_TREE:
		if auto_register_children:
			refresh_child_rigs()
		_adopt_child_camera_if_needed()
		_update_processing()
	elif what == NOTIFICATION_EXIT_TREE:
		_reset_runtime_state(true)
	elif what == NOTIFICATION_PAUSED or what == NOTIFICATION_UNPAUSED:
		_paused_dirty = true


func _process(delta: float) -> void:
	step(delta)


func _physics_process(delta: float) -> void:
	step(delta)


## Registers a rig node (`AaaFollowRig`, `AaaOrbitRig`, or custom rig with the rig methods).
func register_rig(rig: Node3D) -> void:
	if not is_instance_valid(rig) or not _is_rig_node(rig):
		return
	_prune_invalid_rigs()
	if not _rigs.has(rig):
		_rigs.append(rig)
		_update_processing()


## Unregisters a rig node. If it is currently active or blending out, the next `step()` hands over smoothly.
func unregister_rig(rig: Node3D) -> void:
	_prune_invalid_rigs()
	var idx := _rigs.find(rig)
	if idx >= 0:
		_rigs.remove_at(idx)
	if _has_from_rig and is_instance_valid(_from_rig) and _from_rig == rig:
		_promote_from_to_coast()
		_from_rig = null
		_has_from_rig = false
	_update_processing()


## Scans direct children for camera rigs and registers any not already tracked.
func refresh_child_rigs() -> void:
	_prune_invalid_rigs()
	for child: Node in get_children():
		var rig := child as Node3D
		if rig != null and _is_rig_node(rig) and not _rigs.has(rig):
			_rigs.append(rig)
	_update_processing()


## Returns a snapshot copy of currently registered valid rigs.
func get_rigs() -> Array[Node3D]:
	var out: Array[Node3D] = []
	for rig: Node3D in _rigs:
		if is_instance_valid(rig):
			out.append(rig)
	return out


## Returns the currently active rig, or null if none is active.
func get_active_rig() -> Node3D:
	return _active_rig if is_instance_valid(_active_rig) else null


## True while a smooth blend between rigs is in progress.
func is_blending() -> bool:
	return _blend_active


## Adds procedural shake trauma in [0, 1] and wakes processing if needed.
func add_trauma(amount: float) -> void:
	shake.add_trauma(amount)
	_update_processing()


## Sets global shake scale (0.0 disables shake completely).
func set_shake_intensity_scale(p_scale: float) -> void:
	shake_intensity_scale = p_scale


## True if the optional debug mesh node is currently instantiated.
func has_debug_view() -> bool:
	return is_instance_valid(_debug_node)


## Resets all runtime tracking, blend, wall-avoidance, and shake state.
func reset() -> void:
	_reset_runtime_state(false)
	_update_processing()


## Immediately snaps the brain and camera to the highest-priority available rig with zero blend and zero velocity.
func snap_to_active() -> void:
	_prune_invalid_rigs()
	var best := _pick_best_rig()
	_blend_active = false
	_from_rig = null
	_has_from_rig = false
	_blend_elapsed = 0.0
	_blend_duration = 0.0
	_active_rig = best
	_has_active_rig = best != null
	wall_avoid.reset()
	last_frame_shape_casts = 0
	if best == null:
		_has_pose = false
		return
	_reset_rig(best)
	_step_rig(best, 0.0)
	var xform := _rig_transform(best)
	var pivot := _rig_pivot(best)
	var fov := _rig_fov(best)
	var rot := xform.basis.orthonormalized().get_rotation_quaternion().normalized()
	_out_pos = xform.origin
	_out_vel = Vector3.ZERO
	_out_rot = rot
	_out_ang_vel = Vector3.ZERO
	_out_pivot = pivot
	_out_pivot_vel = Vector3.ZERO
	_out_fov = fov
	_out_fov_vel = 0.0
	_has_pose = true
	_paused_dirty = false
	_apply_final_pose(pivot, xform.origin, Basis(rot).orthonormalized(), fov, 0.0)


## Advances rig selection, C1-continuous blending, shake, single-cast wall avoidance, and camera output by `dt` seconds.
func step(dt: float) -> void:
	if _in_step or not is_finite(dt) or dt <= 0.0:
		return
	var clamp_cap := maxf(max_delta_s, 0.001) if is_finite(max_delta_s) else 0.1
	var safe_dt := minf(dt, clamp_cap)
	_in_step = true
	last_frame_shape_casts = 0

	var emit_changed: bool = false
	var sig_prev_rig: Node3D = null
	var sig_curr_rig: Node3D = null
	var emit_blend_start: bool = false
	var sig_from_rig: Node3D = null
	var sig_blend_dur: float = 0.0
	var emit_blend_end: bool = false

	_prune_invalid_rigs()
	var best := _pick_best_rig()
	var active_valid := _has_active_rig and is_instance_valid(_active_rig)
	var prev_valid: Node3D = _active_rig if active_valid else null
	var active_was_freed := _has_active_rig and (not active_valid)
	if active_was_freed:
		_active_rig = null
		_has_active_rig = false

	if best != prev_valid or active_was_freed:
		emit_changed = true
		sig_prev_rig = prev_valid
		sig_curr_rig = best
		if best == null:
			_active_rig = null
			_has_active_rig = false
			_from_rig = null
			_has_from_rig = false
			_blend_active = false
			_out_vel = Vector3.ZERO
			_out_ang_vel = Vector3.ZERO
			_out_pivot_vel = Vector3.ZERO
			_out_fov_vel = 0.0
		else:
			var dur := _rig_blend_duration(best)
			if not _has_pose or dur <= 1e-5:
				_blend_active = false
				_from_rig = null
				_has_from_rig = false
				_active_rig = best
				_has_active_rig = true
				wall_avoid.reset()
				_reset_rig(best)
			else:
				var was_from := _has_from_rig and is_instance_valid(_from_rig) and best == _from_rig
				var can_live_from := (not _blend_active) and prev_valid != null and _is_rig_available(prev_valid)
				if can_live_from:
					_from_rig = prev_valid
					_has_from_rig = true
					_seed_from_last_from_output()
				else:
					_from_rig = null
					_has_from_rig = false
					_seed_coast_from_output()
				if not was_from:
					_reset_rig(best)
					var prev_tgt := _rig_target(prev_valid) if prev_valid != null else null
					var next_tgt := _rig_target(best)
					if prev_tgt != null and prev_tgt == next_tgt:
						_seed_rig_pivot_velocity(best, _out_pivot_vel)
				_active_rig = best
				_has_active_rig = true
				_blend_active = true
				_blend_elapsed = 0.0
				_blend_duration = dur
				emit_blend_start = true
				sig_from_rig = _from_rig
				sig_blend_dur = dur

	if not _has_active_rig:
		shake.step(safe_dt)
		_in_step = false
		_update_processing()
		if emit_changed:
			active_rig_changed.emit(sig_prev_rig if is_instance_valid(sig_prev_rig) else null, null)
		return

	_step_rig(_active_rig, safe_dt)
	var to_xform := _rig_transform(_active_rig)
	var to_pivot := _rig_pivot(_active_rig)
	var to_fov := _rig_fov(_active_rig)
	var to_rot := to_xform.basis.orthonormalized().get_rotation_quaternion().normalized()
	var out_pos := to_xform.origin
	var out_rot := to_rot
	var out_pivot := to_pivot
	var out_fov := to_fov

	if _blend_active:
		_blend_elapsed += safe_dt
		if _blend_elapsed >= _blend_duration:
			_blend_active = false
			_from_rig = null
			_has_from_rig = false
			emit_blend_end = true
		else:
			var from_pos: Vector3
			var from_rot: Quaternion
			var from_pivot: Vector3
			var from_fov: float
			if _has_from_rig and is_instance_valid(_from_rig) and _is_rig_available(_from_rig):
				_step_rig(_from_rig, safe_dt)
				var fx := _rig_transform(_from_rig)
				from_pos = fx.origin
				from_rot = fx.basis.orthonormalized().get_rotation_quaternion().normalized()
				from_pivot = _rig_pivot(_from_rig)
				from_fov = _rig_fov(_from_rig)
				if safe_dt > 1e-6:
					_from_last_vel = (from_pos - _from_last_pos) / safe_dt
					_from_last_ang_vel = _angular_velocity(_from_last_rot, from_rot, safe_dt)
					_from_last_pivot_vel = (from_pivot - _from_last_pivot) / safe_dt
					_from_last_fov_vel = (from_fov - _from_last_fov) / safe_dt
				_from_last_pos = from_pos
				_from_last_rot = from_rot
				_from_last_pivot = from_pivot
				_from_last_fov = from_fov
			else:
				if _has_from_rig:
					_promote_from_to_coast()
					_from_rig = null
					_has_from_rig = false
				_coast_elapsed += safe_dt
				var factor := (1.0 - exp(-COAST_DECAY * _coast_elapsed)) / COAST_DECAY
				from_pos = _coast_pos + _coast_vel * factor
				from_rot = _integrate_rotation(_coast_rot, _coast_ang_vel, factor)
				from_pivot = _coast_pivot + _coast_pivot_vel * factor
				from_fov = clampf(_coast_fov + _coast_fov_vel * factor, 10.0, 140.0)
			var u := clampf(_blend_elapsed / _blend_duration, 0.0, 1.0)
			var w := u * u * u * (u * (u * 6.0 - 15.0) + 10.0)
			if from_rot.dot(to_rot) < 0.0:
				to_rot = -to_rot
			out_pos = from_pos.lerp(to_xform.origin, w)
			out_rot = from_rot.slerp(to_rot, w).normalized()
			out_pivot = from_pivot.lerp(to_pivot, w)
			out_fov = lerpf(from_fov, to_fov, w)

	if not _has_pose or _paused_dirty:
		_out_vel = Vector3.ZERO
		_out_ang_vel = Vector3.ZERO
		_out_pivot_vel = Vector3.ZERO
		_out_fov_vel = 0.0
		_paused_dirty = false
	elif safe_dt > 1e-6:
		_out_vel = (out_pos - _out_pos) / safe_dt
		_out_ang_vel = _angular_velocity(_out_rot, out_rot, safe_dt)
		_out_pivot_vel = (out_pivot - _out_pivot) / safe_dt
		_out_fov_vel = (out_fov - _out_fov) / safe_dt
	_out_pos = out_pos
	_out_rot = out_rot
	_out_pivot = out_pivot
	_out_fov = out_fov
	_has_pose = true

	shake.step(safe_dt)
	var base_basis := Basis(out_rot).orthonormalized()
	var desired_pos := out_pos
	var final_basis := base_basis
	if shake.is_active():
		desired_pos = out_pos + base_basis * shake.position_offset
		final_basis = (base_basis * Basis.from_euler(shake.rotation_offset)).orthonormalized()
	_apply_final_pose(out_pivot, desired_pos, final_basis, out_fov, safe_dt)

	_in_step = false
	if emit_changed:
		active_rig_changed.emit(
			sig_prev_rig if is_instance_valid(sig_prev_rig) else null,
			sig_curr_rig if is_instance_valid(sig_curr_rig) else null
		)
	if emit_blend_start and is_instance_valid(_active_rig) and _active_rig == sig_curr_rig:
		blend_started.emit(
			sig_from_rig if is_instance_valid(sig_from_rig) else null,
			sig_curr_rig if is_instance_valid(sig_curr_rig) else null,
			sig_blend_dur
		)
	if emit_blend_end and is_instance_valid(_active_rig):
		blend_finished.emit(_active_rig)


func _apply_final_pose(pivot: Vector3, desired_pos: Vector3, final_basis: Basis, fov: float, dt: float) -> void:
	var resolved_pos := desired_pos
	if wall_avoid_enabled and is_inside_tree():
		var world := get_world_3d()
		if world != null:
			resolved_pos = wall_avoid.resolve(world.direct_space_state, pivot, desired_pos, dt)
			last_frame_shape_casts = wall_avoid.last_frame_casts
	last_pivot = pivot
	last_desired_position = desired_pos
	last_resolved_position = resolved_pos
	if is_instance_valid(camera) and camera.is_inside_tree() and resolved_pos.is_finite() and final_basis.is_finite():
		camera.global_transform = Transform3D(final_basis, resolved_pos)
		camera.fov = clampf(fov, 10.0, 140.0) if is_finite(fov) else 65.0
	if debug_draw:
		_update_debug_view(pivot, desired_pos, resolved_pos)


func _reset_runtime_state(exiting_tree: bool) -> void:
	set_process(false)
	set_physics_process(false)
	_active_rig = null
	_has_active_rig = false
	_from_rig = null
	_has_from_rig = false
	_blend_active = false
	_blend_elapsed = 0.0
	_blend_duration = 0.0
	_has_pose = false
	_paused_dirty = false
	_out_vel = Vector3.ZERO
	_out_ang_vel = Vector3.ZERO
	_out_pivot_vel = Vector3.ZERO
	_out_fov_vel = 0.0
	_coast_vel = Vector3.ZERO
	_coast_ang_vel = Vector3.ZERO
	_coast_pivot_vel = Vector3.ZERO
	_coast_fov_vel = 0.0
	_coast_elapsed = 0.0
	last_frame_shape_casts = 0
	wall_avoid.reset()
	shake.reset()
	for rig: Node3D in _rigs:
		if is_instance_valid(rig):
			_reset_rig(rig)
	if exiting_tree:
		if _debug_mesh != null:
			_debug_mesh.clear_surfaces()
	elif not debug_draw:
		_teardown_debug()


func _update_processing() -> void:
	if not is_inside_tree() or not enabled or manual_step:
		set_process(false)
		set_physics_process(false)
		return
	var need_tick := not _rigs.is_empty() or _has_active_rig or _blend_active or shake.is_active()
	set_process(need_tick and update_mode == UpdateMode.IDLE)
	set_physics_process(need_tick and update_mode == UpdateMode.PHYSICS)


func _adopt_child_camera_if_needed() -> void:
	if is_instance_valid(camera):
		return
	for child: Node in get_children():
		var cam := child as Camera3D
		if cam != null:
			camera = cam
			return


func _on_child_entered(node: Node) -> void:
	var rig := node as Node3D
	if rig != null and _is_rig_node(rig):
		register_rig(rig)
	elif not is_instance_valid(camera) and node is Camera3D:
		camera = node as Camera3D


func _on_child_exiting(node: Node) -> void:
	var rig := node as Node3D
	if rig != null and _is_rig_node(rig):
		unregister_rig(rig)


func _prune_invalid_rigs() -> void:
	var idx := _rigs.size() - 1
	while idx >= 0:
		if not is_instance_valid(_rigs[idx]):
			_rigs.remove_at(idx)
		idx -= 1


func _pick_best_rig() -> Node3D:
	var best: Node3D = null
	var best_prio: int = -2147483648
	for rig: Node3D in _rigs:
		if not is_instance_valid(rig) or not _is_rig_available(rig):
			continue
		var prio := _rig_priority(rig)
		if best == null or prio >= best_prio:
			best = rig
			best_prio = prio
	return best


func _seed_coast_from_output() -> void:
	_coast_pos = _out_pos
	_coast_vel = _out_vel
	_coast_rot = _out_rot
	_coast_ang_vel = _out_ang_vel
	_coast_pivot = _out_pivot
	_coast_pivot_vel = _out_pivot_vel
	_coast_fov = _out_fov
	_coast_fov_vel = _out_fov_vel
	_coast_elapsed = 0.0


func _seed_from_last_from_output() -> void:
	_from_last_pos = _out_pos
	_from_last_vel = _out_vel
	_from_last_rot = _out_rot
	_from_last_ang_vel = _out_ang_vel
	_from_last_pivot = _out_pivot
	_from_last_pivot_vel = _out_pivot_vel
	_from_last_fov = _out_fov
	_from_last_fov_vel = _out_fov_vel


func _promote_from_to_coast() -> void:
	_coast_pos = _from_last_pos
	_coast_vel = _from_last_vel
	_coast_rot = _from_last_rot
	_coast_ang_vel = _from_last_ang_vel
	_coast_pivot = _from_last_pivot
	_coast_pivot_vel = _from_last_pivot_vel
	_coast_fov = _from_last_fov
	_coast_fov_vel = _from_last_fov_vel
	_coast_elapsed = 0.0


func _is_rig_node(rig: Node3D) -> bool:
	return (rig is FollowRig) or (rig is OrbitRig) or (
		rig.has_method(&"is_rig_available")
		and rig.has_method(&"step_rig")
		and rig.has_method(&"get_camera_transform")
		and rig.has_method(&"get_pivot_position")
	)


func _is_rig_available(rig: Node3D) -> bool:
	if rig is FollowRig:
		return (rig as FollowRig).is_rig_available()
	if rig is OrbitRig:
		return (rig as OrbitRig).is_rig_available()
	return bool(rig.call(&"is_rig_available"))


func _rig_priority(rig: Node3D) -> int:
	if rig is FollowRig:
		return (rig as FollowRig).priority
	if rig is OrbitRig:
		return (rig as OrbitRig).priority
	if &"priority" in rig:
		var raw: Variant = rig.get(&"priority")
		if raw is int or raw is float:
			return int(raw)
	return 0


func _rig_blend_duration(rig: Node3D) -> float:
	var raw: float = default_blend_duration
	if rig is FollowRig:
		raw = (rig as FollowRig).blend_duration
	elif rig is OrbitRig:
		raw = (rig as OrbitRig).blend_duration
	elif &"blend_duration" in rig:
		var raw_val: Variant = rig.get(&"blend_duration")
		if raw_val is int or raw_val is float:
			raw = float(raw_val)
	return maxf(raw, 0.0) if is_finite(raw) else 0.0


func _reset_rig(rig: Node3D) -> void:
	if rig is FollowRig:
		(rig as FollowRig).reset_rig_state()
	elif rig is OrbitRig:
		(rig as OrbitRig).reset_rig_state()
	elif rig.has_method(&"reset_rig_state"):
		rig.call(&"reset_rig_state")


func _rig_target(rig: Node3D) -> Node3D:
	if rig is FollowRig:
		var t := (rig as FollowRig).target
		return t if is_instance_valid(t) else null
	if rig is OrbitRig:
		var t := (rig as OrbitRig).target
		return t if is_instance_valid(t) else null
	if &"target" in rig:
		var raw: Variant = rig.get(&"target")
		if raw is Node3D and is_instance_valid(raw):
			return raw as Node3D
	return null


func _seed_rig_pivot_velocity(rig: Node3D, vel: Vector3) -> void:
	if rig is FollowRig:
		(rig as FollowRig).seed_pivot_velocity(vel)
	elif rig is OrbitRig:
		(rig as OrbitRig).seed_pivot_velocity(vel)
	elif rig.has_method(&"seed_pivot_velocity"):
		rig.call(&"seed_pivot_velocity", vel)


func _step_rig(rig: Node3D, dt: float) -> void:
	if rig is FollowRig:
		(rig as FollowRig).step_rig(dt)
	elif rig is OrbitRig:
		(rig as OrbitRig).step_rig(dt)
	else:
		rig.call(&"step_rig", dt)


func _rig_transform(rig: Node3D) -> Transform3D:
	if rig is FollowRig:
		return (rig as FollowRig).get_camera_transform()
	if rig is OrbitRig:
		return (rig as OrbitRig).get_camera_transform()
	return rig.call(&"get_camera_transform") as Transform3D


func _rig_pivot(rig: Node3D) -> Vector3:
	if rig is FollowRig:
		return (rig as FollowRig).get_pivot_position()
	if rig is OrbitRig:
		return (rig as OrbitRig).get_pivot_position()
	return rig.call(&"get_pivot_position") as Vector3


func _rig_fov(rig: Node3D) -> float:
	if rig is FollowRig:
		return (rig as FollowRig).get_camera_fov()
	if rig is OrbitRig:
		return (rig as OrbitRig).get_camera_fov()
	if rig.has_method(&"get_camera_fov"):
		var raw_fov: Variant = rig.call(&"get_camera_fov")
		if raw_fov is int or raw_fov is float:
			var f := float(raw_fov)
			return clampf(f, 10.0, 140.0) if is_finite(f) else 65.0
	return 65.0


static func _angular_velocity(q_prev: Quaternion, q_curr: Quaternion, dt: float) -> Vector3:
	var a := q_prev
	if a.dot(q_curr) < 0.0:
		a = -a
	var dq := (q_curr * a.inverse()).normalized()
	if dq.w < 0.0:
		dq = -dq
	var v := Vector3(dq.x, dq.y, dq.z)
	var v_len := v.length()
	if v_len <= 1e-6 or dt <= 1e-6:
		return Vector3.ZERO
	return (v / v_len) * (2.0 * atan2(v_len, dq.w) / dt)


static func _integrate_rotation(q_start: Quaternion, ang_vel: Vector3, factor: float) -> Quaternion:
	var theta_vec := ang_vel * factor
	var theta := theta_vec.length()
	if theta <= 1e-6:
		return q_start
	return (Quaternion(theta_vec / theta, theta) * q_start).normalized()


func _ensure_debug_view() -> void:
	if is_instance_valid(_debug_node) or not is_inside_tree():
		return
	_debug_mesh = ImmediateMesh.new()
	_debug_mat = StandardMaterial3D.new()
	_debug_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_debug_mat.vertex_color_use_as_albedo = true
	_debug_node = MeshInstance3D.new()
	_debug_node.name = "AaaCameraDebug"
	_debug_node.mesh = _debug_mesh
	_debug_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_debug_node.top_level = true
	add_child(_debug_node)


func _teardown_debug() -> void:
	if is_instance_valid(_debug_node):
		if _debug_node.get_parent() != null:
			_debug_node.get_parent().remove_child(_debug_node)
		_debug_node.queue_free()
	_debug_node = null
	_debug_mesh = null
	_debug_mat = null


func _update_debug_view(pivot: Vector3, desired_pos: Vector3, resolved_pos: Vector3) -> void:
	_ensure_debug_view()
	if _debug_mesh == null:
		return
	_debug_mesh.clear_surfaces()
	_debug_mesh.surface_begin(Mesh.PRIMITIVE_LINES, _debug_mat)
	# Desired boom in amber, resolved boom in red (blocked) or green (clear).
	_debug_line(pivot, desired_pos, Color(1.0, 0.75, 0.1))
	var boom_col := Color(0.95, 0.2, 0.2) if wall_avoid.last_blocked else Color(0.2, 0.9, 0.35)
	_debug_line(pivot, resolved_pos, boom_col)
	# Pivot cross in cyan.
	var c := Color(0.1, 0.85, 1.0)
	_debug_line(pivot - Vector3(0.15, 0.0, 0.0), pivot + Vector3(0.15, 0.0, 0.0), c)
	_debug_line(pivot - Vector3(0.0, 0.15, 0.0), pivot + Vector3(0.0, 0.15, 0.0), c)
	_debug_line(pivot - Vector3(0.0, 0.0, 0.15), pivot + Vector3(0.0, 0.0, 0.15), c)
	# Probe sphere rings (XY, XZ, YZ) around the resolved camera position.
	var r := wall_avoid.probe_radius
	var ring_col := Color(0.95, 0.3, 0.85) if _blend_active else boom_col
	const SEGS := 12
	for seg: int in range(SEGS):
		var a0 := TAU * float(seg) / float(SEGS)
		var a1 := TAU * float(seg + 1) / float(SEGS)
		var c0 := cos(a0) * r
		var s0 := sin(a0) * r
		var c1 := cos(a1) * r
		var s1 := sin(a1) * r
		_debug_line(resolved_pos + Vector3(c0, 0.0, s0), resolved_pos + Vector3(c1, 0.0, s1), ring_col)
		_debug_line(resolved_pos + Vector3(c0, s0, 0.0), resolved_pos + Vector3(c1, s1, 0.0), ring_col)
		_debug_line(resolved_pos + Vector3(0.0, c0, s0), resolved_pos + Vector3(0.0, c1, s1), ring_col)
	_debug_mesh.surface_end()


func _debug_line(a: Vector3, b: Vector3, col: Color) -> void:
	_debug_mesh.surface_set_color(col)
	_debug_mesh.surface_add_vertex(a)
	_debug_mesh.surface_set_color(col)
	_debug_mesh.surface_add_vertex(b)
