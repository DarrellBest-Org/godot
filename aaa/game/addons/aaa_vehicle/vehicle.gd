class_name AaaVehicle
extends RigidBody3D
## Raycast 4-wheel vehicle on Jolt Physics: spring-damper suspension with anti-roll bars, Pacejka combined-slip tyres,
## engine torque curve, automatic gearbox, ABS/locked brakes, hill-hold static contact stick, and zero-cost sleeping.
##
## Runs strictly inside `_integrate_forces`, which Jolt skips completely when the body is asleep (0 ms/step asleep).
## No autoloads, no `_physics_process`, and `_process` is only active while `debug_draw` is enabled and the vehicle
## is moving. Share a single `AaaVehicleSetup` resource across any number of vehicles safely.

## Emitted after the active gear changes (`1..N` forward, `-1` reverse).
signal gear_changed(gear: int)
## Emitted when the vehicle enters (`true`) or exits (`false`) sleep.
signal sleep_changed(asleep: bool)

const WHEEL_COUNT := 4
const FL := 0
const FR := 1
const RL := 2
const RR := 3

## Shared vehicle specification resource. A default `AaaVehicleSetup` is created if left null.
@export var setup: AaaVehicleSetup:
	get:
		return _setup
	set(value):
		_set_setup(value)

## Physics collision mask used by the four suspension raycasts.
@export_flags_3d_physics var wheel_collision_mask: int = 1:
	get:
		return _wheel_collision_mask
	set(value):
		_wheel_collision_mask = value
		_sync_wheel_rays()
## Optional visual wheel nodes in order [FL, FR, RL, RR]. Updated only while awake.
@export var wheel_nodes: Array[Node3D] = []

## Draws suspension struts, contact patches, tyre forces, and velocity when enabled (zero cost when false or asleep).
@export var debug_draw: bool = false:
	get:
		return _debug_draw
	set(value):
		_set_debug_draw(value)

## Driver throttle command in [0.0, 1.0].
var throttle: float = 0.0:
	get:
		return _throttle
	set(value):
		var v := clampf(AaaVehicleSetup.finite_float(value, 0.0), 0.0, 1.0)
		var wake_needed := v > 0.01 and absf(v - _throttle) > 1e-5
		_throttle = v
		if wake_needed or (v > 0.01 and sleeping):
			wake()

## Driver service brake command in [0.0, 1.0].
var brake: float = 0.0:
	get:
		return _brake
	set(value):
		var v := clampf(AaaVehicleSetup.finite_float(value, 0.0), 0.0, 1.0)
		var released := _brake > 0.05 and v <= 0.05 and not _hill_hold_enabled and not _handbrake
		_brake = v
		if released:
			wake()

## Driver steering command in [-1.0, 1.0] (positive = left, negative = right).
var steer: float = 0.0:
	get:
		return _steer
	set(value):
		_steer = clampf(AaaVehicleSetup.finite_float(value, 0.0), -1.0, 1.0)

## Parking brake engagement. Releasing it wakes the vehicle.
var handbrake: bool = false:
	get:
		return _handbrake
	set(value):
		var released := _handbrake and not value
		_handbrake = value
		if released:
			wake()

## Reverse gear request.
var reverse: bool = false:
	get:
		return _reverse
	set(value):
		if _reverse != value:
			_reverse = value
			if _throttle > 0.01:
				wake()

## Active gear (1..N forward, -1 reverse).
var current_gear: int = 1
## Current engine speed in RPM.
var engine_rpm: float = 900.0
## Forward speed along the vehicle heading in m/s (signed).
var speed_mps: float = 0.0
## Magnitude of linear speed in km/h.
var speed_kmh: float = 0.0
## Current steered equivalent bicycle angle in radians (positive = left).
var current_steer_rad: float = 0.0
## Total physics force-integration steps executed since creation or `reset_state()`.
var step_count: int = 0
## Microseconds spent in the most recent `_integrate_forces` call.
var last_step_usec: int = 0

var _setup: AaaVehicleSetup
var _wheel_collision_mask: int = 1
var _debug_draw: bool = false
var _throttle: float = 0.0
var _brake: float = 0.0
var _steer: float = 0.0
var _handbrake: bool = false
var _reverse: bool = false

# Cached setup parameters (refreshed by `apply_setup()`, zero Resource lookups in the hot loop).
var _mass_kg: float = 1500.0
var _wheelbase_m: float = 2.70
var _half_track_m: float = 0.78
var _wheel_radius_m: float = 0.34
var _inv_wheel_radius: float = 1.0 / 0.34
var _max_steer_rad: float = deg_to_rad(32.0)
var _ackermann: float = 1.0
var _steer_rate: float = 6.0
var _rest_len: float = 0.36
var _travel_m: float = 0.24
var _min_strut_len: float = 0.12
var _spring_k: float = 47966.0
var _damper_c: float = 3817.0
var _arb_k: float = 18000.0
var _roll_height_ratio: float = 0.55
var _mu_peak: float = 1.05
var _long_b: float = 12.0
var _long_c: float = 1.65
var _long_e: float = 0.0
var _lat_b: float = 12.0
var _lat_c: float = 1.45
var _lat_e: float = 0.0
var _idle_rpm: float = 900.0
var _peak_torque_nm: float = 340.0
var _peak_torque_rpm: float = 4200.0
var _redline_rpm: float = 6800.0
var _shift_up_rpm: float = 6400.0
var _shift_down_rpm: float = 2600.0
var _shift_time_s: float = 0.18
var _gears: PackedFloat32Array = PackedFloat32Array([3.45, 2.05, 1.42, 1.05, 0.84, 0.69])
var _reverse_ratio: float = 3.20
var _final_drive: float = 3.70
var _eff: float = 0.90
var _drive_bias: float = 0.50
var _engine_brake_nm: float = 25.0
var _max_brake_n: float = 22000.0
var _brake_bias: float = 0.65
var _abs_enabled: bool = true
var _aero_const: float = 0.40425
var _crr: float = 0.015
var _hill_hold_enabled: bool = true
var _sleep_lin: float = 0.06
var _sleep_ang: float = 0.06
var _sleep_delay: float = 0.45
var _static_ride_h: float = 0.4833

# Fixed-size per-wheel buffers (allocated once in `_init`, zero heap allocations per step).
var _attach_local := PackedVector3Array([Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO])
var _wheel_grounded: Array[bool] = [false, false, false, false]
var _wheel_comp := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _prev_comp := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_normal_n := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_slip_ratio := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_slip_angle := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_long_n := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_lat_n := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_steer := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _wheel_spin_rad := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
var _hit_pos := PackedVector3Array([Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO])
var _hit_normal := PackedVector3Array([Vector3.UP, Vector3.UP, Vector3.UP, Vector3.UP])
var _attach_world := PackedVector3Array([Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO])
var _wheel_fwd_world := PackedVector3Array([Vector3.FORWARD, Vector3.FORWARD, Vector3.FORWARD, Vector3.FORWARD])
var _wheel_right_world := PackedVector3Array([Vector3.RIGHT, Vector3.RIGHT, Vector3.RIGHT, Vector3.RIGHT])
var _stick_active: Array[bool] = [false, false, false, false]
var _stick_point := PackedVector3Array([Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO])

var _wheel_rays: Array[RayCast3D] = []
var _auto_collider: CollisionShape3D
var _debug_mesh: ImmediateMesh
var _debug_inst: MeshInstance3D
var _debug_dirty: bool = false
var _last_vel_world: Vector3 = Vector3.ZERO
var _last_com_world: Vector3 = Vector3.ZERO
var _shift_timer: float = 0.0
var _sleep_timer: float = 0.0
var _asleep_cached: bool = false


func _init() -> void:
	set_process(false)
	set_physics_process(false)
	linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	linear_damp = 0.0
	angular_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	angular_damp = 0.0


func _ready() -> void:
	if _setup == null:
		_setup = AaaVehicleSetup.new()
	if not _setup.changed.is_connected(apply_setup):
		_setup.changed.connect(apply_setup)
	if not sleeping_state_changed.is_connected(_on_sleeping_state_changed):
		sleeping_state_changed.connect(_on_sleeping_state_changed)
	_ensure_collider()
	_ensure_wheel_rays()
	apply_setup()
	if _debug_draw:
		_ensure_debug_mesh()


func _enter_tree() -> void:
	if _setup != null and not _setup.changed.is_connected(apply_setup):
		_setup.changed.connect(apply_setup)
	_clear_transient_contacts()
	if _debug_draw:
		_ensure_debug_mesh()


func _exit_tree() -> void:
	if _setup != null and _setup.changed.is_connected(apply_setup):
		_setup.changed.disconnect(apply_setup)
	_clear_transient_contacts()
	_free_debug_mesh()
	set_process(false)


## Sets all driver inputs at once, sanitizing non-finite values and waking the vehicle when active.
func set_controls(throttle_in: float, brake_in: float, steer_in: float,
		handbrake_in: bool = false, reverse_in: bool = false) -> void:
	handbrake = handbrake_in
	reverse = reverse_in
	brake = brake_in
	steer = steer_in
	throttle = throttle_in


## Re-caches all derived parameters from `setup` and updates mass, centre of mass, rays, and auto-collider dimensions.
func apply_setup() -> void:
	var s := _setup if _setup != null else AaaVehicleSetup.new()
	_mass_kg = clampf(AaaVehicleSetup.finite_float(s.mass_kg, 1500.0), 50.0, 50000.0)
	_wheelbase_m = clampf(AaaVehicleSetup.finite_float(s.wheelbase_m, 2.70), 0.5, 12.0)
	_half_track_m = clampf(AaaVehicleSetup.finite_float(s.track_width_m, 1.56), 0.4, 4.0) * 0.5
	_wheel_radius_m = clampf(AaaVehicleSetup.finite_float(s.wheel_radius_m, 0.34), 0.08, 1.5)
	_inv_wheel_radius = 1.0 / _wheel_radius_m
	_max_steer_rad = deg_to_rad(clampf(AaaVehicleSetup.finite_float(s.max_steer_deg, 32.0), 1.0, 75.0))
	_ackermann = clampf(AaaVehicleSetup.finite_float(s.ackermann_factor, 1.0), 0.0, 1.0)
	_steer_rate = clampf(AaaVehicleSetup.finite_float(s.steer_rate_rad_s, 6.0), 0.5, 40.0)
	_rest_len = clampf(AaaVehicleSetup.finite_float(s.suspension_rest_length_m, 0.36), 0.08, 1.5)
	_travel_m = clampf(AaaVehicleSetup.finite_float(s.suspension_travel_m, 0.24), 0.04, _rest_len)
	_min_strut_len = _rest_len - _travel_m
	_spring_k = s.spring_stiffness_npm()
	_damper_c = s.damper_rate_nspm()
	_arb_k = clampf(AaaVehicleSetup.finite_float(s.anti_roll_stiffness_npm, 18000.0), 0.0, 200000.0)
	_roll_height_ratio = clampf(AaaVehicleSetup.finite_float(s.roll_force_height_ratio, 0.55), 0.0, 1.0)
	_mu_peak = clampf(AaaVehicleSetup.finite_float(s.tyre_peak_mu, 1.05), 0.05, 3.0)
	_long_b = clampf(AaaVehicleSetup.finite_float(s.tyre_long_b, 12.0), 1.0, 30.0)
	_long_c = clampf(AaaVehicleSetup.finite_float(s.tyre_long_c, 1.65), 0.5, 2.5)
	_long_e = clampf(AaaVehicleSetup.finite_float(s.tyre_long_e, 0.0), -2.0, 1.0)
	_lat_b = clampf(AaaVehicleSetup.finite_float(s.tyre_lat_b, 12.0), 1.0, 30.0)
	_lat_c = clampf(AaaVehicleSetup.finite_float(s.tyre_lat_c, 1.45), 0.5, 2.5)
	_lat_e = clampf(AaaVehicleSetup.finite_float(s.tyre_lat_e, 0.0), -2.0, 1.0)
	_idle_rpm = clampf(AaaVehicleSetup.finite_float(s.idle_rpm, 900.0), 300.0, 3000.0)
	_peak_torque_nm = clampf(AaaVehicleSetup.finite_float(s.engine_peak_torque_nm, 340.0), 10.0, 5000.0)
	_redline_rpm = clampf(AaaVehicleSetup.finite_float(s.redline_rpm, 6800.0), _idle_rpm + 1000.0, 18000.0)
	_peak_torque_rpm = clampf(AaaVehicleSetup.finite_float(s.peak_torque_rpm, 4200.0), _idle_rpm + 200.0, _redline_rpm - 200.0)
	_shift_up_rpm = clampf(AaaVehicleSetup.finite_float(s.shift_up_rpm, 6400.0), _idle_rpm + 500.0, _redline_rpm)
	_shift_down_rpm = clampf(AaaVehicleSetup.finite_float(s.shift_down_rpm, 2600.0), _idle_rpm, _shift_up_rpm - 400.0)
	_shift_time_s = clampf(AaaVehicleSetup.finite_float(s.shift_time_s, 0.18), 0.0, 1.0)
	_gears = s.safe_gear_ratios()
	_reverse_ratio = clampf(AaaVehicleSetup.finite_float(s.reverse_ratio, 3.20), 0.5, 10.0)
	_final_drive = clampf(AaaVehicleSetup.finite_float(s.final_drive, 3.70), 0.5, 10.0)
	_eff = clampf(AaaVehicleSetup.finite_float(s.drivetrain_efficiency, 0.90), 0.2, 1.0)
	_drive_bias = clampf(AaaVehicleSetup.finite_float(s.drive_bias, 0.50), 0.0, 1.0)
	_engine_brake_nm = clampf(AaaVehicleSetup.finite_float(s.engine_brake_torque_nm, 25.0), 0.0, 300.0)
	_max_brake_n = clampf(AaaVehicleSetup.finite_float(s.max_brake_force_n, 22000.0), 500.0, 200000.0)
	_brake_bias = clampf(AaaVehicleSetup.finite_float(s.brake_bias, 0.65), 0.1, 0.9)
	_abs_enabled = s.abs_enabled
	_aero_const = 0.5 * AaaVehicleSetup.AIR_DENSITY_KG_M3 * clampf(
			AaaVehicleSetup.finite_float(s.drag_coefficient, 0.30), 0.0, 2.0) * clampf(
			AaaVehicleSetup.finite_float(s.frontal_area_m2, 2.20), 0.1, 15.0)
	_crr = clampf(AaaVehicleSetup.finite_float(s.rolling_resistance, 0.015), 0.0, 0.2)
	_hill_hold_enabled = s.hill_hold_enabled
	_sleep_lin = clampf(AaaVehicleSetup.finite_float(s.sleep_linear_speed_mps, 0.06), 0.005, 0.5)
	_sleep_ang = clampf(AaaVehicleSetup.finite_float(s.sleep_angular_speed_rps, 0.06), 0.005, 0.5)
	_sleep_delay = clampf(AaaVehicleSetup.finite_float(s.sleep_delay_s, 0.45), 0.05, 5.0)

	var attach_y := clampf(AaaVehicleSetup.finite_float(s.attach_height_m, 0.14), -0.5, 1.5)
	var half_l := _wheelbase_m * 0.5
	_attach_local[FL] = Vector3(-_half_track_m, attach_y, -half_l)
	_attach_local[FR] = Vector3(_half_track_m, attach_y, -half_l)
	_attach_local[RL] = Vector3(-_half_track_m, attach_y, half_l)
	_attach_local[RR] = Vector3(_half_track_m, attach_y, half_l)

	var gravity_mag := float(ProjectSettings.get_setting("physics/3d/default_gravity", AaaVehicleSetup.DEFAULT_GRAVITY_MPS2))
	_static_ride_h = s.static_ride_height_m(gravity_mag)
	var com_h := clampf(AaaVehicleSetup.finite_float(s.center_of_mass_height_m, 0.45), 0.1, minf(3.0, _wheelbase_m))
	var com_z := clampf(AaaVehicleSetup.finite_float(s.center_of_mass_z_offset_m, 0.0), -half_l * 0.8, half_l * 0.8)
	mass = _mass_kg
	center_of_mass_mode = RigidBody3D.CENTER_OF_MASS_MODE_CUSTOM
	center_of_mass = Vector3(0.0, com_h - _static_ride_h, com_z)
	current_gear = clampi(current_gear, 1, _gears.size()) if current_gear > 0 else -1
	engine_rpm = maxf(engine_rpm, _idle_rpm)
	_update_auto_collider()
	_sync_wheel_rays()


## Returns the static ride height of the body origin above flat ground, in metres.
func get_static_ride_height_m() -> float:
	return _static_ride_h


## Wakes a sleeping vehicle and resets its sleep timer.
func wake() -> void:
	_sleep_timer = 0.0
	if sleeping or _asleep_cached:
		sleeping = false
	if _asleep_cached:
		_asleep_cached = false
		sleep_changed.emit(false)


## Resets velocities, driver controls, gearbox, wheel slip, and contact anchors cleanly.
func reset_state() -> void:
	linear_velocity = Vector3.ZERO
	angular_velocity = Vector3.ZERO
	_throttle = 0.0
	_brake = 0.0
	_steer = 0.0
	_handbrake = false
	_reverse = false
	current_steer_rad = 0.0
	current_gear = 1
	engine_rpm = _idle_rpm
	speed_mps = 0.0
	speed_kmh = 0.0
	_shift_timer = 0.0
	step_count = 0
	last_step_usec = 0
	_clear_transient_contacts()
	wake()


## Returns a snapshot dictionary of vehicle and per-wheel state for telemetry, plots, and tests.
func get_telemetry() -> Dictionary:
	var b := global_basis if is_inside_tree() else basis
	var up := b.y
	var roll_deg := rad_to_deg(atan2(-b.x.y, maxf(absf(up.y), 1e-4)))
	var pitch_deg := rad_to_deg(atan2(b.z.y, maxf(absf(up.y), 1e-4)))
	var wheels: Array[Dictionary] = []
	for w in WHEEL_COUNT:
		wheels.append({
			"grounded": _wheel_grounded[w],
			"compression_m": _wheel_comp[w],
			"compression_ratio": _wheel_comp[w] / maxf(_travel_m, 1e-4),
			"normal_force_n": _wheel_normal_n[w],
			"slip_ratio": _wheel_slip_ratio[w],
			"slip_angle_deg": rad_to_deg(_wheel_slip_angle[w]),
			"long_force_n": _wheel_long_n[w],
			"lat_force_n": _wheel_lat_n[w],
		})
	return {
		"speed_mps": speed_mps,
		"speed_kmh": speed_kmh,
		"rpm": engine_rpm,
		"gear": current_gear,
		"shifting": _shift_timer > 0.0,
		"sleeping": sleeping,
		"throttle": _throttle,
		"brake": _brake,
		"steer": _steer,
		"handbrake": _handbrake,
		"roll_deg": roll_deg,
		"pitch_deg": pitch_deg,
		"up_y": up.y,
		"step_count": step_count,
		"last_step_usec": last_step_usec,
		"wheels": wheels,
	}


func _integrate_forces(state: PhysicsDirectBodyState3D) -> void:
	var t0 := Time.get_ticks_usec()
	var dt := state.step
	if not is_finite(dt) or dt <= 0.0:
		return
	if _asleep_cached:
		_asleep_cached = false
		_sleep_timer = 0.0
		sleep_changed.emit(false)

	if _wheel_rays.size() != WHEEL_COUNT:
		_ensure_wheel_rays()
		_sync_wheel_rays()
	if _setup == null:
		_setup = AaaVehicleSetup.new()
		apply_setup()

	var xform := state.transform
	var basis := xform.basis
	var origin := xform.origin
	var up := basis.y
	var down := -up
	var fwd := -basis.z
	var lin_vel := state.linear_velocity
	var ang_vel := state.angular_velocity
	var com_world := origin + state.center_of_mass
	var gravity := state.total_gravity
	var g_mag := gravity.length()

	speed_mps = lin_vel.dot(fwd)
	var lin_speed := lin_vel.length()
	speed_kmh = lin_speed * 3.6

	# 1. Steering angle smoothing and Ackermann wheel angles.
	var target_steer := _steer * _max_steer_rad
	current_steer_rad = move_toward(current_steer_rad, target_steer, _steer_rate * dt)
	var abs_steer := absf(current_steer_rad)
	if abs_steer < 1e-5:
		_wheel_steer[FL] = 0.0
		_wheel_steer[FR] = 0.0
	else:
		var r_turn := _wheelbase_m / tan(abs_steer)
		var inner := atan2(_wheelbase_m, maxf(0.1, r_turn - _half_track_m))
		var outer := atan2(_wheelbase_m, r_turn + _half_track_m)
		inner = lerpf(abs_steer, inner, _ackermann)
		outer = lerpf(abs_steer, outer, _ackermann)
		if current_steer_rad > 0.0:
			_wheel_steer[FL] = inner
			_wheel_steer[FR] = outer
		else:
			_wheel_steer[FL] = -outer
			_wheel_steer[FR] = -inner
	_wheel_steer[RL] = 0.0
	_wheel_steer[RR] = 0.0

	# 2. Raycast suspension via 4 disabled child RayCast3D nodes (stack RayResult, zero Dictionary allocations).
	var m_corner := _mass_kg * 0.25
	var k_eff := minf(_spring_k, 0.45 * m_corner / (dt * dt))
	var c_eff := minf(_damper_c, 0.35 * m_corner / dt)
	var grounded_count := 0

	for w in WHEEL_COUNT:
		var attach_w := origin + basis * _attach_local[w]
		_attach_world[w] = attach_w
		var rc := _wheel_rays[w]
		if not is_instance_valid(rc):
			_wheel_grounded[w] = false
			_wheel_normal_n[w] = 0.0
			_stick_active[w] = false
			continue
		rc.force_raycast_update()
		if not rc.is_colliding():
			_wheel_grounded[w] = false
			_wheel_comp[w] = 0.0
			_prev_comp[w] = 0.0
			_wheel_normal_n[w] = 0.0
			_wheel_slip_ratio[w] = 0.0
			_wheel_slip_angle[w] = 0.0
			_wheel_long_n[w] = 0.0
			_wheel_lat_n[w] = 0.0
			_stick_active[w] = false
			continue
		var h_pos := rc.get_collision_point()
		var h_nrm := rc.get_collision_normal()
		if not h_pos.is_finite() or not h_nrm.is_finite() or h_nrm.length_squared() < 1e-6:
			_wheel_grounded[w] = false
			_wheel_normal_n[w] = 0.0
			_stick_active[w] = false
			continue
		h_nrm = h_nrm.normalized()
		var dist := (h_pos - attach_w).dot(down)
		var strut_len := clampf(dist - _wheel_radius_m, _min_strut_len, _rest_len)
		var comp := _rest_len - strut_len
		var was_grounded := _wheel_grounded[w]
		var comp_vel := (comp - _prev_comp[w]) / dt if was_grounded else -(
				lin_vel + ang_vel.cross(attach_w - com_world)).dot(up)
		_prev_comp[w] = comp
		_wheel_comp[w] = comp
		_hit_pos[w] = h_pos
		_hit_normal[w] = h_nrm
		_wheel_grounded[w] = true
		grounded_count += 1
		var bump := 0.0
		var bump_start := _travel_m * 0.85
		if comp > bump_start:
			bump = k_eff * 2.5 * (comp - bump_start)
		_wheel_normal_n[w] = maxf(0.0, k_eff * comp + c_eff * comp_vel + bump)

	# 3. Anti-roll bars (front axle FL/FR and rear axle RL/RR).
	var arb_eff := minf(_arb_k, 0.30 * m_corner / (dt * dt))
	if arb_eff > 0.0:
		var f_front_arb := arb_eff * (_wheel_comp[FL] - _wheel_comp[FR])
		if _wheel_grounded[FL]:
			_wheel_normal_n[FL] = maxf(0.0, _wheel_normal_n[FL] + f_front_arb)
		if _wheel_grounded[FR]:
			_wheel_normal_n[FR] = maxf(0.0, _wheel_normal_n[FR] - f_front_arb)
		var f_rear_arb := arb_eff * (_wheel_comp[RL] - _wheel_comp[RR])
		if _wheel_grounded[RL]:
			_wheel_normal_n[RL] = maxf(0.0, _wheel_normal_n[RL] + f_rear_arb)
		if _wheel_grounded[RR]:
			_wheel_normal_n[RR] = maxf(0.0, _wheel_normal_n[RR] - f_rear_arb)

	var total_normal := _wheel_normal_n[FL] + _wheel_normal_n[FR] + _wheel_normal_n[RL] + _wheel_normal_n[RR]

	# 4. Engine RPM and automatic gearbox.
	var prev_gear := current_gear
	var gear_ratio := _reverse_ratio
	if _reverse and speed_mps <= 1.0:
		current_gear = -1
		_shift_timer = 0.0
		gear_ratio = _reverse_ratio
	else:
		if current_gear < 1:
			current_gear = 1
		gear_ratio = _gears[clampi(current_gear - 1, 0, _gears.size() - 1)]
	var wheel_rpm := (absf(speed_mps) * _inv_wheel_radius) * gear_ratio * _final_drive * (60.0 / TAU)
	engine_rpm = clampf(maxf(_idle_rpm, wheel_rpm), _idle_rpm, _redline_rpm + 250.0)
	if current_gear > 0 and _shift_timer <= 0.0:
		if current_gear < _gears.size() and engine_rpm >= _shift_up_rpm and _throttle > 0.1:
			current_gear += 1
			_shift_timer = _shift_time_s
		elif current_gear > 1 and engine_rpm <= _shift_down_rpm:
			current_gear -= 1
			_shift_timer = _shift_time_s * 0.5
		gear_ratio = _gears[clampi(current_gear - 1, 0, _gears.size() - 1)]
	var drive_force_total := 0.0
	if _shift_timer > 0.0:
		_shift_timer = maxf(0.0, _shift_timer - dt)
	elif _throttle > 0.0:
		var sign_dir := -1.0 if current_gear < 0 else 1.0
		var eng_tq := _eval_engine_torque(engine_rpm)
		drive_force_total = sign_dir * _throttle * eng_tq * gear_ratio * _final_drive * _eff * _inv_wheel_radius

	# 5. Tyre forces, hill-hold static contact stick, and sleep check.
	var want_hold := (_throttle <= 0.01) and (_handbrake or _brake > 0.05 or _hill_hold_enabled)
	var all_sticking := grounded_count == WHEEL_COUNT and want_hold and _stick_active[FL] and _stick_active[FR] and _stick_active[RL] and _stick_active[RR]
	var omega_stick := minf(12.0, 0.25 / dt)
	var g_denom := maxf(g_mag * 0.25, 1.0)
	var want_sleep := can_sleep and all_sticking and lin_speed < _sleep_lin and ang_vel.length() < _sleep_ang

	if want_sleep:
		_sleep_timer += dt
		if _sleep_timer >= _sleep_delay:
			state.linear_velocity = Vector3.ZERO
			state.angular_velocity = Vector3.ZERO
			# Post-_integrate_forces _sync_body_state syncs `sleeping = true` and emits `sleeping_state_changed`,
			# which fires `sleep_changed(true)` with `sleeping == true` so a re-entrant `wake()` wakes Jolt cleanly.
			state.sleeping = true
			_debug_dirty = false
			set_process(false)
			step_count += 1
			last_step_usec = Time.get_ticks_usec() - t0
			return
	else:
		_sleep_timer = 0.0

	var front_drive_share := (1.0 - _drive_bias) * 0.5
	var rear_drive_share := _drive_bias * 0.5
	var front_brake_cap := _max_brake_n * _brake_bias * 0.5
	var rear_brake_cap := _max_brake_n * (1.0 - _brake_bias) * 0.5

	for w in WHEEL_COUNT:
		if not _wheel_grounded[w] or _wheel_normal_n[w] <= 0.0:
			_wheel_long_n[w] = 0.0
			_wheel_lat_n[w] = 0.0
			_wheel_slip_ratio[w] = 0.0
			_wheel_slip_angle[w] = 0.0
			_stick_active[w] = false
			continue
		var f_n := _wheel_normal_n[w]
		var h_pos := _hit_pos[w]
		var h_nrm := _hit_normal[w]
		var attach_w := _attach_world[w]

		# Suspension normal push at the strut mount (strictly along surface normal so slopes never add phantom thrust).
		var susp_force := h_nrm * f_n
		if susp_force.is_finite():
			state.apply_force(susp_force, attach_w - origin)

		# Wheel local frame projected onto the road plane.
		var w_steer := _wheel_steer[w]
		var steered_fwd := fwd if absf(w_steer) < 1e-5 else fwd.rotated(up, w_steer)
		var w_fwd := steered_fwd - h_nrm * steered_fwd.dot(h_nrm)
		w_fwd = w_fwd.normalized() if w_fwd.length_squared() > 1e-6 else fwd
		var w_right := w_fwd.cross(h_nrm)
		w_right = w_right.normalized() if w_right.length_squared() > 1e-6 else basis.x
		_wheel_fwd_world[w] = w_fwd
		_wheel_right_world[w] = w_right

		var v_contact := lin_vel + ang_vel.cross(h_pos - com_world)
		var v_tangent := v_contact - h_nrm * v_contact.dot(h_nrm)
		var v_long := v_tangent.dot(w_fwd)
		var v_lat := v_tangent.dot(w_right)
		var m_w := minf(_mass_kg * (f_n / maxf(total_normal, 1.0)), f_n / g_denom)
		var f_cap := _mu_peak * f_n
		var is_front := w < 2
		var com_at_wheel := h_pos + up * (com_world - h_pos).dot(up)
		var lat_pos := com_at_wheel.lerp(h_pos, _roll_height_ratio)

		# Static contact stick (hill-hold / handbrake / stopped service brake): zero creep on slopes.
		if want_hold and (v_tangent.length() < 0.35 or _stick_active[w]):
			if not _stick_active[w]:
				_stick_active[w] = true
				_stick_point[w] = h_pos
			var err := h_pos - _stick_point[w]
			var err_t := err - h_nrm * err.dot(h_nrm)
			var g_tangent := gravity - h_nrm * gravity.dot(h_nrm)
			var f_hold := -m_w * g_tangent - (m_w * omega_stick * omega_stick) * err_t - (2.0 * m_w * omega_stick) * v_tangent
			var f_hold_len := f_hold.length()
			if f_hold_len > f_cap:
				f_hold = f_hold * (f_cap / f_hold_len)
				if err_t.length() > 0.02:
					_stick_active[w] = false
					_stick_point[w] = h_pos
			_wheel_long_n[w] = f_hold.dot(w_fwd)
			_wheel_lat_n[w] = f_hold.dot(w_right)
			_wheel_slip_ratio[w] = 0.0
			_wheel_slip_angle[w] = 0.0
			if f_hold.is_finite():
				state.apply_force(f_hold, lat_pos - origin)
			continue
		_stick_active[w] = false

		# Longitudinal tyre force (drive, brakes, rolling resistance, Pacejka slip).
		var rear_handbraked := _handbrake and not is_front
		var f_drive_w := 0.0 if rear_handbraked else drive_force_total * (front_drive_share if is_front else rear_drive_share)
		var f_brake_req := _brake * (front_brake_cap if is_front else rear_brake_cap)
		if rear_handbraked:
			f_brake_req = maxf(f_brake_req, f_cap * 1.25)
		var f_long := f_drive_w
		var slip_k := 0.0
		var need_drive_slip := false
		if f_brake_req > 0.0:
			var stop_cap := m_w * absf(v_long) / dt
			var b_eff := f_brake_req
			var locked := false
			if b_eff > f_cap:
				if _abs_enabled and not rear_handbraked:
					b_eff = f_cap
				else:
					b_eff = f_cap * absf(AaaVehicleSetup.pacejka(-1.0, _long_b, _long_c, _long_e))
					locked = true
			var abs_drive := absf(f_drive_w)
			if abs_drive > 0.0:
				if abs_drive <= b_eff:
					var b_rem := b_eff - abs_drive
					f_long = -signf(v_long) * minf(b_rem, stop_cap)
				else:
					f_long = signf(f_drive_w) * (abs_drive - b_eff)
					need_drive_slip = true
			else:
				f_long = -signf(v_long) * minf(b_eff, stop_cap)
			if not need_drive_slip:
				if locked and absf(v_long) > 0.01:
					slip_k = -1.0 * signf(v_long)
				elif absf(f_long) > 1e-4:
					slip_k = signf(f_long) * _invert_pacejka_long(absf(f_long) / maxf(f_cap, 1.0))
		elif absf(f_drive_w) > 0.0:
			need_drive_slip = true
		elif absf(v_long) > 0.05 and _engine_brake_nm > 0.0:
			var eb := (_engine_brake_nm * gear_ratio * _final_drive * _inv_wheel_radius) * (
					front_drive_share if is_front else rear_drive_share)
			f_long -= signf(v_long) * minf(eb, m_w * absf(v_long) / dt)

		if need_drive_slip:
			var abs_d := absf(f_long)
			if abs_d <= f_cap:
				slip_k = signf(f_long) * _invert_pacejka_long(abs_d / maxf(f_cap, 1.0))
			else:
				var excess := (abs_d - f_cap) / maxf(f_cap, 1.0)
				slip_k = signf(f_long) * clampf(0.12 + excess * 0.6, 0.12, 2.0)
				f_long = signf(f_long) * f_cap * absf(AaaVehicleSetup.pacejka(slip_k, _long_b, _long_c, _long_e))

		# Lateral tyre force (Pacejka slip angle with unconditional per-tick impulse cap for 30-144 Hz stability).
		var alpha := -atan2(v_lat, maxf(absf(v_long), 0.5))
		var f_lat := f_cap * AaaVehicleSetup.pacejka(alpha, _lat_b, _lat_c, _lat_e)
		var lat_stab := 0.85 * m_w * absf(v_lat) / dt
		f_lat = clampf(f_lat, -lat_stab, lat_stab)

		# Combined friction ellipse (Kamm's circle).
		var f_comb := sqrt(f_long * f_long + f_lat * f_lat)
		if f_comb > f_cap and f_comb > 1e-5:
			var scale_f := f_cap / f_comb
			f_long *= scale_f
			f_lat *= scale_f

		# Rolling resistance (tyre hysteresis, opposes wheel rolling direction without reversing motion).
		var f_roll := 0.0
		if absf(v_long) > 0.01:
			f_roll = -signf(v_long) * minf(_crr * f_n, m_w * absf(v_long) / dt)
		var f_long_total := f_long + f_roll

		_wheel_slip_ratio[w] = slip_k
		_wheel_slip_angle[w] = alpha
		_wheel_long_n[w] = f_long_total
		_wheel_lat_n[w] = f_lat
		_wheel_spin_rad[w] = wrapf(_wheel_spin_rad[w] + (v_long * _inv_wheel_radius) * (1.0 + slip_k) * dt, -TAU, TAU)

		var long_vec := w_fwd * f_long_total
		var lat_vec := w_right * f_lat
		if long_vec.is_finite():
			state.apply_force(long_vec, h_pos - origin)
		if lat_vec.is_finite():
			state.apply_force(lat_vec, lat_pos - origin)

	# 6. Aerodynamic drag at CoM.
	if lin_speed > 0.05 and _aero_const > 0.0:
		var f_aero := -lin_vel * (_aero_const * lin_speed)
		if f_aero.is_finite():
			state.apply_central_force(f_aero)

	# 7. Optional visual wheel node placement (zero cost when `wheel_nodes` is empty).
	if not wheel_nodes.is_empty():
		var count := mini(wheel_nodes.size(), WHEEL_COUNT)
		for w in count:
			var wn := wheel_nodes[w]
			if not is_instance_valid(wn):
				continue
			var strut := _rest_len - _wheel_comp[w]
			wn.position = _attach_local[w] + Vector3(0.0, -strut, 0.0)
			wn.basis = Basis(Vector3.UP, _wheel_steer[w]) * Basis(Vector3.RIGHT, -_wheel_spin_rad[w])

	_last_vel_world = lin_vel
	_last_com_world = com_world
	if _debug_draw:
		_debug_dirty = true
		set_process(true)

	step_count += 1
	last_step_usec = Time.get_ticks_usec() - t0
	if current_gear != prev_gear:
		gear_changed.emit(current_gear)


func _process(_delta: float) -> void:
	if not _debug_draw or not _debug_dirty or _debug_mesh == null:
		set_process(false)
		return
	_debug_dirty = false
	_redraw_debug()
	if sleeping:
		set_process(false)


func _redraw_debug() -> void:
	if not is_inside_tree():
		return
	_debug_mesh.clear_surfaces()
	_debug_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	var f_scale := 1.0 / maxf(_mass_kg * 3.0, 1000.0)
	for w in WHEEL_COUNT:
		var a := _attach_world[w]
		var strut := _rest_len - _wheel_comp[w]
		var hub := a - global_basis.y * strut
		var ratio := clampf(_wheel_comp[w] / maxf(_travel_m, 1e-4), 0.0, 1.0)
		var col := Color(ratio, 1.0 - ratio * 0.6, 0.15)
		_debug_line(a, hub, col)
		if _wheel_grounded[w]:
			var hp := _hit_pos[w]
			var slip_mag := clampf(absf(_wheel_slip_ratio[w]) + absf(_wheel_slip_angle[w]) * 2.0, 0.0, 1.0)
			var pcol := Color(1.0, 1.0 - slip_mag, 1.0 - slip_mag)
			_debug_line(hp - _wheel_right_world[w] * 0.12, hp + _wheel_right_world[w] * 0.12, pcol)
			_debug_line(hp - _wheel_fwd_world[w] * 0.12, hp + _wheel_fwd_world[w] * 0.12, pcol)
			_debug_line(hp, hp + _hit_normal[w] * (_wheel_normal_n[w] * f_scale), Color(0.2, 0.9, 1.0))
			var lcol := Color(0.2, 1.0, 0.3) if _wheel_long_n[w] >= 0.0 else Color(1.0, 0.25, 0.2)
			_debug_line(hp, hp + _wheel_fwd_world[w] * (_wheel_long_n[w] * f_scale), lcol)
			_debug_line(hp, hp + _wheel_right_world[w] * (_wheel_lat_n[w] * f_scale), Color(1.0, 0.85, 0.15))
	_debug_line(_last_com_world, _last_com_world + _last_vel_world * 0.12, Color(0.25, 0.55, 1.0))
	_debug_mesh.surface_end()


func _debug_line(a: Vector3, b: Vector3, color: Color) -> void:
	_debug_mesh.surface_set_color(color)
	_debug_mesh.surface_add_vertex(a)
	_debug_mesh.surface_set_color(color)
	_debug_mesh.surface_add_vertex(b)


func _set_setup(value: AaaVehicleSetup) -> void:
	if _setup == value:
		return
	if _setup != null and _setup.changed.is_connected(apply_setup):
		_setup.changed.disconnect(apply_setup)
	_setup = value
	if _setup != null and is_inside_tree() and not _setup.changed.is_connected(apply_setup):
		_setup.changed.connect(apply_setup)
	apply_setup()


func _invert_pacejka_long(u: float) -> float:
	var max_u := sin(minf(_long_c * (PI * 0.45), PI * 0.499))
	var u_clamped := clampf(u, 0.0, maxf(max_u, 1e-4))
	var angle := minf(asin(u_clamped) / _long_c, PI * 0.45)
	return clampf(tan(angle) / _long_b, 0.0, 2.0)


func _eval_engine_torque(rpm: float) -> float:
	if rpm <= _idle_rpm:
		return _peak_torque_nm * 0.72
	if rpm <= _peak_torque_rpm:
		var u := (rpm - _idle_rpm) / (_peak_torque_rpm - _idle_rpm)
		return _peak_torque_nm * (0.72 + 0.28 * (2.0 * u - u * u))
	if rpm <= _redline_rpm:
		var u := (rpm - _peak_torque_rpm) / (_redline_rpm - _peak_torque_rpm)
		return _peak_torque_nm * (1.0 - 0.20 * u * u)
	var over := clampf((rpm - _redline_rpm) / 250.0, 0.0, 1.0)
	return _peak_torque_nm * 0.80 * (1.0 - over)


func _set_debug_draw(value: bool) -> void:
	if _debug_draw == value:
		return
	_debug_draw = value
	if _debug_draw:
		if is_inside_tree():
			_ensure_debug_mesh()
			if not sleeping and step_count > 0:
				_debug_dirty = true
				set_process(true)
	else:
		_debug_dirty = false
		_free_debug_mesh()
		set_process(false)


func _ensure_debug_mesh() -> void:
	if is_instance_valid(_debug_inst):
		return
	_debug_mesh = ImmediateMesh.new()
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.no_depth_test = true
	_debug_inst = MeshInstance3D.new()
	_debug_inst.name = "_AaaVehicleDebug"
	_debug_inst.mesh = _debug_mesh
	_debug_inst.material_override = mat
	_debug_inst.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_debug_inst.top_level = true
	add_child(_debug_inst)


func _free_debug_mesh() -> void:
	if is_instance_valid(_debug_inst):
		_debug_inst.queue_free()
	_debug_inst = null
	_debug_mesh = null


func _ensure_collider() -> void:
	for child in get_children():
		if child is CollisionShape3D:
			return
	_auto_collider = CollisionShape3D.new()
	_auto_collider.name = "_AaaVehicleChassisShape"
	_auto_collider.shape = BoxShape3D.new()
	add_child(_auto_collider)


func _update_auto_collider() -> void:
	if not is_instance_valid(_auto_collider):
		return
	var box := _auto_collider.shape as BoxShape3D
	if box == null:
		return
	box.size = Vector3(_half_track_m * 2.1, 0.55, _wheelbase_m * 1.55)
	_auto_collider.position = Vector3(0.0, 0.25, 0.0)


func _ensure_wheel_rays() -> void:
	if _wheel_rays.size() == WHEEL_COUNT:
		var all_ok := true
		for rc in _wheel_rays:
			if not is_instance_valid(rc):
				all_ok = false
				break
		if all_ok:
			return
	for rc in _wheel_rays:
		if is_instance_valid(rc):
			rc.queue_free()
	_wheel_rays.clear()
	for w in WHEEL_COUNT:
		var rc := RayCast3D.new()
		rc.name = "_AaaWheelRay%d" % w
		rc.enabled = false
		rc.exclude_parent = true
		rc.collide_with_areas = false
		rc.collide_with_bodies = true
		rc.hit_from_inside = false
		add_child(rc)
		_wheel_rays.append(rc)


func _sync_wheel_rays() -> void:
	var max_ray := _rest_len + _wheel_radius_m
	for w in _wheel_rays.size():
		var rc := _wheel_rays[w]
		if not is_instance_valid(rc):
			continue
		rc.position = _attach_local[w]
		rc.target_position = Vector3(0.0, -max_ray, 0.0)
		rc.collision_mask = _wheel_collision_mask


func _clear_transient_contacts() -> void:
	_sleep_timer = 0.0
	for w in WHEEL_COUNT:
		_wheel_grounded[w] = false
		_wheel_comp[w] = 0.0
		_prev_comp[w] = 0.0
		_wheel_normal_n[w] = 0.0
		_wheel_slip_ratio[w] = 0.0
		_wheel_slip_angle[w] = 0.0
		_wheel_long_n[w] = 0.0
		_wheel_lat_n[w] = 0.0
		_stick_active[w] = false
		_stick_point[w] = Vector3.ZERO


func _on_sleeping_state_changed() -> void:
	var now_asleep := sleeping
	if now_asleep == _asleep_cached:
		return
	_asleep_cached = now_asleep
	if now_asleep:
		_debug_dirty = false
		set_process(false)
	else:
		_sleep_timer = 0.0
	sleep_changed.emit(now_asleep)
