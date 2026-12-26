class_name AaaFollowRig
extends Node3D
## Third-person follow camera rig with shoulder offset, horizontal look-ahead, and exact critically damped tracking.
##
## Driven exclusively by `AaaCameraBrain` via `step_rig(dt)` (never registers `_process` or `_physics_process`), so
## inactive rigs cost zero CPU. Uses an exact closed-form critically damped spring for a piecewise-linear moving
## target so 30 fps and 144 fps track the same continuous trajectory within millimetres.

## Priority used by `AaaCameraBrain`; higher wins.
@export var priority: int = 10
## Toggle to enable or disable this rig without removing it from the tree.
@export var active: bool = true
## Target node to follow; if freed or outside the tree, `is_rig_available()` returns false.
@export var target: Node3D = null
## Blend duration in seconds when `AaaCameraBrain` switches to this rig (0 = cut).
@export_range(0.0, 5.0, 0.01, "suffix:s") var blend_duration: float = 0.35
## Vertical field of view in degrees.
@export_range(10.0, 140.0, 0.5, "suffix:deg") var fov: float = 65.0
## World-space offset from `target.global_position` to the wall-avoidance pivot, in metres.
@export var pivot_offset: Vector3 = Vector3(0.0, 1.55, 0.0)
## Right/up shoulder framing offset in camera local axes, in metres.
@export var shoulder_offset: Vector3 = Vector3(0.4, 0.12, 0.0)
## Boom distance behind the pivot, in metres.
@export_range(0.2, 30.0, 0.05, "suffix:m") var distance: float = 3.2
## Camera pitch in degrees (negative looks slightly downward from above).
@export_range(-80.0, 80.0, 0.5, "suffix:deg") var pitch_degrees: float = -12.0
## Critically damped spring frequency (rad/s) for pivot tracking (0 = instant snap).
@export_range(0.0, 40.0, 0.5, "suffix:rad/s") var position_damping: float = 12.0
## Critically damped spring frequency (rad/s) for heading alignment (0 = instant snap).
@export_range(0.0, 40.0, 0.5, "suffix:rad/s") var rotation_damping: float = 10.0
## Horizontal look-ahead time in seconds (0 disables look-ahead).
@export_range(0.0, 2.0, 0.05, "suffix:s") var look_ahead_time: float = 0.12
## Maximum horizontal look-ahead distance in metres.
@export_range(0.0, 5.0, 0.05, "suffix:m") var max_look_ahead: float = 1.0
## When true, tracks the target's horizontal -Z forward yaw; otherwise holds `fixed_yaw_degrees`.
@export var align_to_target_heading: bool = true
## Fixed world yaw in degrees used when `align_to_target_heading` is false.
@export_range(-180.0, 180.0, 1.0, "suffix:deg") var fixed_yaw_degrees: float = 0.0

var _initialized: bool = false
var _seeded_vel: Vector3 = Vector3.ZERO
var _prev_raw_pivot: Vector3 = Vector3.ZERO
var _damped_pivot: Vector3 = Vector3.ZERO
var _pivot_vel: Vector3 = Vector3.ZERO
var _damped_look_ahead: Vector3 = Vector3.ZERO
var _prev_target_yaw: float = 0.0
var _damped_yaw: float = 0.0
var _yaw_vel: float = 0.0
var _current_pivot: Vector3 = Vector3.ZERO
var _current_transform: Transform3D = Transform3D.IDENTITY


func _ready() -> void:
	set_process(false)
	set_physics_process(false)


func _exit_tree() -> void:
	reset_rig_state()


## True when this rig can supply a valid live camera pose.
func is_rig_available() -> bool:
	return active and is_inside_tree() and is_instance_valid(target) and target.is_inside_tree()


## Resets damped state so the next `step_rig` snaps cleanly with no stale velocity.
func reset_rig_state() -> void:
	_initialized = false
	_seeded_vel = Vector3.ZERO
	_pivot_vel = Vector3.ZERO
	_damped_look_ahead = Vector3.ZERO
	_yaw_vel = 0.0


## Seeds the target pivot velocity used on initial activation when handing over between rigs sharing a target.
func seed_pivot_velocity(vel: Vector3) -> void:
	if vel.is_finite():
		_seeded_vel = vel


## Advances follow tracking by `dt` seconds.
func step_rig(dt: float) -> void:
	if not is_rig_available():
		return
	var target_pos := target.global_position
	if not target_pos.is_finite():
		return
	var safe_pivot_off := pivot_offset if pivot_offset.is_finite() else Vector3.ZERO
	var raw_pivot := target_pos + safe_pivot_off
	var desired_yaw := _read_desired_yaw()
	if not _initialized:
		_initialized = true
		_prev_raw_pivot = raw_pivot
		var init_omega := maxf(position_damping, 0.0) if is_finite(position_damping) else 0.0
		if init_omega > 0.0 and _seeded_vel.length_squared() > 1e-8:
			_damped_pivot = raw_pivot - _seeded_vel * (2.0 / init_omega)
			_pivot_vel = _seeded_vel
		else:
			_damped_pivot = raw_pivot
			_pivot_vel = Vector3.ZERO
		_seeded_vel = Vector3.ZERO
		_damped_look_ahead = Vector3.ZERO
		_prev_target_yaw = desired_yaw
		_damped_yaw = desired_yaw
		_yaw_vel = 0.0
		_compose_transform(raw_pivot)
		return
	if not is_finite(dt) or dt <= 0.0:
		_compose_transform(raw_pivot)
		return
	var target_vel := (raw_pivot - _prev_raw_pivot) / dt if dt > 1e-6 else Vector3.ZERO
	var la_time := maxf(look_ahead_time, 0.0) if is_finite(look_ahead_time) else 0.0
	var la_max := maxf(max_look_ahead, 0.0) if is_finite(max_look_ahead) else 0.0
	var look_ahead := Vector3(target_vel.x, 0.0, target_vel.z) * la_time
	if la_max <= 0.0:
		look_ahead = Vector3.ZERO
	else:
		look_ahead = look_ahead.limit_length(la_max)
	var pos_omega := maxf(position_damping, 0.0) if is_finite(position_damping) else 0.0
	if pos_omega <= 0.0:
		_damped_pivot = raw_pivot
		_pivot_vel = Vector3.ZERO
		_damped_look_ahead = look_ahead
	else:
		var lag := target_vel * (2.0 / pos_omega)
		var y0 := _damped_pivot - (_prev_raw_pivot - lag)
		var y0_dot := _pivot_vel - target_vel
		var b := y0_dot + pos_omega * y0
		var e := exp(-pos_omega * dt)
		_damped_pivot = (raw_pivot - lag) + (y0 + b * dt) * e
		_pivot_vel = target_vel + (y0_dot - pos_omega * b * dt) * e
		_damped_look_ahead = look_ahead + (_damped_look_ahead - look_ahead) * e
	var rot_omega := maxf(rotation_damping, 0.0) if is_finite(rotation_damping) else 0.0
	if rot_omega <= 0.0:
		_damped_yaw = desired_yaw
		_yaw_vel = 0.0
	else:
		var yaw_delta := wrapf(desired_yaw - _prev_target_yaw, -PI, PI)
		var yaw_rate := yaw_delta / dt if dt > 1e-6 else 0.0
		var curr_goal_yaw := _damped_yaw + wrapf(desired_yaw - _damped_yaw, -PI, PI)
		var prev_goal_yaw := curr_goal_yaw - yaw_rate * dt
		var y_lag := yaw_rate * (2.0 / rot_omega)
		var sy0 := _damped_yaw - (prev_goal_yaw - y_lag)
		var sy0_dot := _yaw_vel - yaw_rate
		var sb := sy0_dot + rot_omega * sy0
		var se := exp(-rot_omega * dt)
		_damped_yaw = wrapf((curr_goal_yaw - y_lag) + (sy0 + sb * dt) * se, -PI, PI)
		_yaw_vel = yaw_rate + (sy0_dot - rot_omega * sb * dt) * se
	_prev_raw_pivot = raw_pivot
	_prev_target_yaw = desired_yaw
	_compose_transform(raw_pivot)


## Returns the world-space wall-avoidance pivot (anchored at the target's actual pivot to stay inside corridors).
func get_pivot_position() -> Vector3:
	return _current_pivot


## Returns the desired unobstructed world-space camera transform.
func get_camera_transform() -> Transform3D:
	return _current_transform


## Returns the desired vertical field of view in degrees.
func get_camera_fov() -> float:
	return clampf(fov, 10.0, 140.0) if is_finite(fov) else 65.0


func _read_desired_yaw() -> float:
	if not align_to_target_heading:
		return wrapf(deg_to_rad(fixed_yaw_degrees), -PI, PI) if is_finite(fixed_yaw_degrees) else 0.0
	var target_basis := target.global_basis
	if not target_basis.is_finite():
		return _prev_target_yaw
	var fwd := -target_basis.z
	fwd.y = 0.0
	if fwd.length_squared() <= 1e-8:
		return _prev_target_yaw
	return atan2(-fwd.x, -fwd.z)


func _compose_transform(raw_pivot: Vector3) -> void:
	var safe_pitch := deg_to_rad(clampf(pitch_degrees, -85.0, 85.0)) if is_finite(pitch_degrees) else 0.0
	var safe_dist := clampf(distance, 0.05, 100.0) if is_finite(distance) else 3.2
	var safe_shoulder := shoulder_offset if shoulder_offset.is_finite() else Vector3.ZERO
	var rot_basis := (Basis(Vector3.UP, _damped_yaw) * Basis(Vector3.RIGHT, safe_pitch)).orthonormalized()
	var focus := _damped_pivot + _damped_look_ahead
	var cam_pos := focus + rot_basis.x * safe_shoulder.x + rot_basis.y * safe_shoulder.y + rot_basis.z * safe_dist
	_current_pivot = raw_pivot
	_current_transform = Transform3D(rot_basis, cam_pos)
