class_name AaaOrbitRig
extends Node3D
## Player-controlled third-person orbit camera rig with yaw/pitch clamping, zoom, and critically damped tracking.
##
## Driven exclusively by `AaaCameraBrain` via `step_rig(dt)` (never registers `_process` or `_physics_process`).
## Uses exact closed-form piecewise-linear critically damped springs on pivot, angles, and boom distance so
## 30 fps and 144 fps stay within millimetres during continuous movement and panning.

## Priority used by `AaaCameraBrain`; higher wins.
@export var priority: int = 20
## Toggle to enable or disable this rig without removing it from the tree.
@export var active: bool = true
## Target node to orbit around; if freed or outside the tree, `is_rig_available()` returns false.
@export var target: Node3D = null
## Blend duration in seconds when `AaaCameraBrain` switches to this rig (0 = cut).
@export_range(0.0, 5.0, 0.01, "suffix:s") var blend_duration: float = 0.35
## Vertical field of view in degrees.
@export_range(10.0, 140.0, 0.5, "suffix:deg") var fov: float = 65.0
## World-space offset from `target.global_position` to the orbit pivot, in metres.
@export var pivot_offset: Vector3 = Vector3(0.0, 1.55, 0.0)
## Right/up shoulder framing offset in camera local axes, in metres.
@export var shoulder_offset: Vector3 = Vector3.ZERO
## Desired boom distance behind the pivot, in metres.
@export_range(0.3, 60.0, 0.05, "suffix:m") var distance: float = 4.0
## Minimum allowed boom distance when zooming in, in metres.
@export_range(0.2, 40.0, 0.05, "suffix:m") var min_distance: float = 1.2
## Maximum allowed boom distance when zooming out, in metres.
@export_range(0.5, 80.0, 0.05, "suffix:m") var max_distance: float = 8.0
## Minimum pitch angle in degrees (looking down).
@export_range(-85.0, 0.0, 0.5, "suffix:deg") var min_pitch_degrees: float = -70.0
## Maximum pitch angle in degrees (looking up).
@export_range(0.0, 85.0, 0.5, "suffix:deg") var max_pitch_degrees: float = 65.0
## Initial yaw in degrees used on first activation.
@export_range(-180.0, 180.0, 1.0, "suffix:deg") var initial_yaw_degrees: float = 0.0
## Initial pitch in degrees used on first activation.
@export_range(-85.0, 85.0, 1.0, "suffix:deg") var initial_pitch_degrees: float = -15.0
## Critically damped spring frequency (rad/s) for pivot tracking (0 = instant snap).
@export_range(0.0, 40.0, 0.5, "suffix:rad/s") var position_damping: float = 14.0
## Critically damped spring frequency (rad/s) for look angle smoothing (0 = instant snap).
@export_range(0.0, 50.0, 0.5, "suffix:rad/s") var look_damping: float = 18.0
## Critically damped spring frequency (rad/s) for zoom smoothing (0 = instant snap).
@export_range(0.0, 40.0, 0.5, "suffix:rad/s") var zoom_damping: float = 12.0

var _pivot_initialized: bool = false
var _seeded_vel: Vector3 = Vector3.ZERO
var _angles_set: bool = false
var _target_yaw: float = 0.0
var _target_pitch: float = -0.26179939
var _prev_target_yaw: float = 0.0
var _prev_target_pitch: float = -0.26179939
var _damped_yaw: float = 0.0
var _yaw_vel: float = 0.0
var _damped_pitch: float = -0.26179939
var _pitch_vel: float = 0.0
var _prev_distance: float = 4.0
var _damped_distance: float = 4.0
var _distance_vel: float = 0.0
var _prev_pivot: Vector3 = Vector3.ZERO
var _damped_pivot: Vector3 = Vector3.ZERO
var _pivot_vel: Vector3 = Vector3.ZERO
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
	_pivot_initialized = false
	_seeded_vel = Vector3.ZERO
	_pivot_vel = Vector3.ZERO
	_yaw_vel = 0.0
	_pitch_vel = 0.0
	_distance_vel = 0.0


## Seeds the target pivot velocity used on initial activation when handing over between rigs sharing a target.
func seed_pivot_velocity(vel: Vector3) -> void:
	if vel.is_finite():
		_seeded_vel = vel


## Applies relative yaw and pitch look deltas in radians; non-finite inputs are ignored.
func add_look_input(delta_yaw_rad: float, delta_pitch_rad: float) -> void:
	if not _angles_set:
		_init_default_angles()
	if is_finite(delta_yaw_rad):
		_target_yaw += delta_yaw_rad
	if is_finite(delta_pitch_rad):
		_target_pitch = _clamp_pitch(_target_pitch + delta_pitch_rad)


## Sets absolute target yaw and pitch in radians; non-finite inputs are ignored.
func set_angles(yaw_rad: float, pitch_rad: float, snap: bool = false) -> void:
	if not (is_finite(yaw_rad) and is_finite(pitch_rad)):
		return
	_angles_set = true
	_target_yaw = yaw_rad
	_target_pitch = _clamp_pitch(pitch_rad)
	if snap:
		_prev_target_yaw = _target_yaw
		_prev_target_pitch = _target_pitch
		_damped_yaw = _target_yaw
		_damped_pitch = _target_pitch
		_yaw_vel = 0.0
		_pitch_vel = 0.0


## Adjusts desired boom distance by `delta_distance_m` metres, clamped to `[min_distance, max_distance]`.
func add_zoom(delta_distance_m: float) -> void:
	if not is_finite(delta_distance_m):
		return
	distance = _clamp_distance(distance + delta_distance_m)


## Current damped orbit yaw in radians.
func get_yaw() -> float:
	return _damped_yaw


## Current damped orbit pitch in radians.
func get_pitch() -> float:
	return _damped_pitch


## Advances orbit tracking by `dt` seconds.
func step_rig(dt: float) -> void:
	if not is_rig_available():
		return
	var target_pos := target.global_position
	if not target_pos.is_finite():
		return
	if not _angles_set:
		_init_default_angles()
	var safe_pivot_off := pivot_offset if pivot_offset.is_finite() else Vector3.ZERO
	var raw_pivot := target_pos + safe_pivot_off
	var goal_dist := _clamp_distance(distance)
	_target_pitch = _clamp_pitch(_target_pitch)
	var first_pivot := not _pivot_initialized
	if first_pivot:
		_pivot_initialized = true
		_prev_pivot = raw_pivot
		var init_omega := maxf(position_damping, 0.0) if is_finite(position_damping) else 0.0
		if init_omega > 0.0 and _seeded_vel.length_squared() > 1e-8:
			_damped_pivot = raw_pivot - _seeded_vel * (2.0 / init_omega)
			_pivot_vel = _seeded_vel
		else:
			_damped_pivot = raw_pivot
			_pivot_vel = Vector3.ZERO
		_seeded_vel = Vector3.ZERO
		_prev_distance = goal_dist
		_damped_distance = goal_dist
		_distance_vel = 0.0
	if not is_finite(dt) or dt <= 0.0:
		_compose_transform(raw_pivot)
		return
	if not first_pivot:
		var pos_omega := maxf(position_damping, 0.0) if is_finite(position_damping) else 0.0
		if pos_omega <= 0.0:
			_damped_pivot = raw_pivot
			_pivot_vel = Vector3.ZERO
		else:
			var pv := (raw_pivot - _prev_pivot) / dt if dt > 1e-6 else Vector3.ZERO
			var lag := pv * (2.0 / pos_omega)
			var y0 := _damped_pivot - (_prev_pivot - lag)
			var y0_dot := _pivot_vel - pv
			var b := y0_dot + pos_omega * y0
			var e := exp(-pos_omega * dt)
			_damped_pivot = (raw_pivot - lag) + (y0 + b * dt) * e
			_pivot_vel = pv + (y0_dot - pos_omega * b * dt) * e
		var zoom_omega := maxf(zoom_damping, 0.0) if is_finite(zoom_damping) else 0.0
		if zoom_omega <= 0.0:
			_damped_distance = goal_dist
			_distance_vel = 0.0
		else:
			var dr := (goal_dist - _prev_distance) / dt if dt > 1e-6 else 0.0
			var d_lag := dr * (2.0 / zoom_omega)
			var dy0 := _damped_distance - (_prev_distance - d_lag)
			var dy0_dot := _distance_vel - dr
			var db := dy0_dot + zoom_omega * dy0
			var ze := exp(-zoom_omega * dt)
			_damped_distance = (goal_dist - d_lag) + (dy0 + db * dt) * ze
			_distance_vel = dr + (dy0_dot - zoom_omega * db * dt) * ze
	var look_omega := maxf(look_damping, 0.0) if is_finite(look_damping) else 0.0
	if look_omega <= 0.0:
		_damped_yaw = _target_yaw
		_damped_pitch = _target_pitch
		_yaw_vel = 0.0
		_pitch_vel = 0.0
	else:
		var yr := (_target_yaw - _prev_target_yaw) / dt if dt > 1e-6 else 0.0
		var y_lag := yr * (2.0 / look_omega)
		var yy0 := _damped_yaw - (_prev_target_yaw - y_lag)
		var yy0_dot := _yaw_vel - yr
		var yb := yy0_dot + look_omega * yy0
		var le := exp(-look_omega * dt)
		_damped_yaw = (_target_yaw - y_lag) + (yy0 + yb * dt) * le
		_yaw_vel = yr + (yy0_dot - look_omega * yb * dt) * le
		var pr := (_target_pitch - _prev_target_pitch) / dt if dt > 1e-6 else 0.0
		var p_lag := pr * (2.0 / look_omega)
		var py0 := _damped_pitch - (_prev_target_pitch - p_lag)
		var py0_dot := _pitch_vel - pr
		var pb := py0_dot + look_omega * py0
		_damped_pitch = (_target_pitch - p_lag) + (py0 + pb * dt) * le
		_pitch_vel = pr + (py0_dot - look_omega * pb * dt) * le
	_prev_pivot = raw_pivot
	_prev_target_yaw = _target_yaw
	_prev_target_pitch = _target_pitch
	_prev_distance = goal_dist
	_compose_transform(raw_pivot)


## Returns the world-space wall-avoidance pivot (anchored at the target's actual pivot).
func get_pivot_position() -> Vector3:
	return _current_pivot


## Returns the desired unobstructed world-space camera transform.
func get_camera_transform() -> Transform3D:
	return _current_transform


## Returns the desired vertical field of view in degrees.
func get_camera_fov() -> float:
	return clampf(fov, 10.0, 140.0) if is_finite(fov) else 65.0


func _init_default_angles() -> void:
	_angles_set = true
	_target_yaw = deg_to_rad(initial_yaw_degrees) if is_finite(initial_yaw_degrees) else 0.0
	_target_pitch = _clamp_pitch(deg_to_rad(initial_pitch_degrees) if is_finite(initial_pitch_degrees) else -0.26)
	_prev_target_yaw = _target_yaw
	_prev_target_pitch = _target_pitch
	_damped_yaw = _target_yaw
	_damped_pitch = _target_pitch


func _clamp_pitch(pitch_rad: float) -> float:
	var lo := deg_to_rad(clampf(min_pitch_degrees, -85.0, 85.0)) if is_finite(min_pitch_degrees) else -1.22
	var hi := deg_to_rad(clampf(max_pitch_degrees, -85.0, 85.0)) if is_finite(max_pitch_degrees) else 1.13
	if lo > hi:
		var tmp := lo
		lo = hi
		hi = tmp
	return clampf(pitch_rad, lo, hi)


func _clamp_distance(dist: float) -> float:
	var lo := clampf(min_distance, 0.1, 100.0) if is_finite(min_distance) else 1.2
	var hi := clampf(max_distance, lo, 200.0) if is_finite(max_distance) else 8.0
	if not is_finite(dist):
		return lo
	return clampf(dist, lo, hi)


func _compose_transform(raw_pivot: Vector3) -> void:
	var safe_shoulder := shoulder_offset if shoulder_offset.is_finite() else Vector3.ZERO
	var safe_dist := maxf(_damped_distance, 0.05)
	var rot_basis := (Basis(Vector3.UP, _damped_yaw) * Basis(Vector3.RIGHT, _damped_pitch)).orthonormalized()
	var cam_pos := _damped_pivot + rot_basis.x * safe_shoulder.x + rot_basis.y * safe_shoulder.y + rot_basis.z * safe_dist
	_current_pivot = raw_pivot
	_current_transform = Transform3D(rot_basis, cam_pos)
