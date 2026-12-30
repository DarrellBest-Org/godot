extends SceneTree
## Headless verification harness for `addons/aaa_vehicle/` (`tests/test_vehicle.py`):
##
##     godot --headless --path game --script res://addons/aaa_vehicle/vehicle_check.gd
##
## Prints one JSON line "BUILD VEHICLE {json}".

const VehicleSetup := preload("res://addons/aaa_vehicle/vehicle_setup.gd")
const Vehicle := preload("res://addons/aaa_vehicle/vehicle.gd")

const TARGET_100_MPS := 100.0 / 3.6


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var gravity_mag := float(ProjectSettings.get_setting("physics/3d/default_gravity", 9.8))
	var setup := VehicleSetup.new()
	var figures := setup.performance_figures(gravity_mag)

	var main_suite := await _run_main_suite(setup, gravity_mag)
	var determinism := await _check_determinism(setup)
	var clocks := await _check_clock_rates(setup)
	var perf := await _check_performance(setup)

	await process_frame
	var orphans_after := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var report := {
		"gravity_mps2": gravity_mag,
		"setup_figures": figures,
		"accel_brake": main_suite["accel_brake"],
		"turning_circle": main_suite["turning_circle"],
		"flat_turn": main_suite["flat_turn"],
		"slope_10deg": main_suite["slope_10deg"],
		"sleep_wake": main_suite["sleep_wake"],
		"two_instances": main_suite["two_instances"],
		"edge_cases": main_suite["edge_cases"],
		"determinism": determinism,
		"clocks": clocks,
		"perf": perf,
		"cpu_ms": perf["single_median_ms"],
		"cpu_40_ms": perf["batch40_median_ms"],
		"asleep_cpu_ms": perf["asleep_cpu_ms"],
		"memory_bytes": perf["batch40_memory_bytes"],
		"orphans_delta": orphans_after - orphans_before,
	}
	print("BUILD VEHICLE " + JSON.stringify(report))
	quit(0)


func _make_arena() -> Node3D:
	var arena := Node3D.new()
	var floor_body := StaticBody3D.new()
	var floor_shape := CollisionShape3D.new()
	floor_shape.shape = WorldBoundaryShape3D.new()
	floor_body.add_child(floor_shape)
	arena.add_child(floor_body)
	root.add_child(arena)
	return arena


func _spawn_car(arena: Node3D, setup: VehicleSetup, pos: Vector3, basis_in: Basis = Basis.IDENTITY) -> Vehicle:
	var car := Vehicle.new()
	car.setup = setup
	car.transform = Transform3D(basis_in, pos)
	arena.add_child(car)
	return car


func _run_main_suite(setup: VehicleSetup, gravity_mag: float) -> Dictionary:
	var arena := _make_arena()
	var h0 := setup.static_ride_height_m(gravity_mag)
	var dt := 1.0 / 60.0

	# Lane 0: 0-100 km/h acceleration followed immediately by 100-0 km/h braking.
	var car_ab := _spawn_car(arena, setup, Vector3(0.0, h0 + 0.02, 0.0))
	car_ab.can_sleep = false
	car_ab.set_controls(0.0, 1.0, 0.0)

	# Lane 1: low-speed full-lock turning circle.
	var car_turn := _spawn_car(arena, setup, Vector3(-80.0, h0 + 0.02, 0.0))
	car_turn.can_sleep = false
	car_turn.set_controls(0.0, 1.0, 0.0)

	# Lane 2: flat high-speed turn + moose-test reversal (must not flip).
	var car_flat := _spawn_car(arena, setup, Vector3(80.0, h0 + 0.02, 0.0))
	car_flat.can_sleep = false
	car_flat.set_controls(0.0, 1.0, 0.0)

	# Lane 3: elevated 10-degree ramp with parked car (awake) + unbraked control car.
	var slope_rad := deg_to_rad(10.0)
	var ramp_basis := Basis(Vector3.RIGHT, slope_rad)
	var ramp_normal := ramp_basis.y
	var ramp_center := Vector3(160.0, 5.0, 0.0)
	var ramp := StaticBody3D.new()
	var ramp_col := CollisionShape3D.new()
	var ramp_box := BoxShape3D.new()
	ramp_box.size = Vector3(30.0, 1.0, 40.0)
	ramp_col.shape = ramp_box
	ramp.add_child(ramp_col)
	ramp.transform = Transform3D(ramp_basis, ramp_center)
	arena.add_child(ramp)
	var slope_top := ramp_center + ramp_normal * 0.5
	var car_slope := _spawn_car(arena, setup, slope_top + ramp_normal * (h0 + 0.02), ramp_basis)
	car_slope.can_sleep = false
	car_slope.set_controls(0.0, 0.0, 0.0)
	var no_hold_setup := setup.duplicate() as VehicleSetup
	no_hold_setup.hill_hold_enabled = false
	var car_slope_free := _spawn_car(
			arena, no_hold_setup, slope_top + Vector3(6.0, 0.0, 0.0) + ramp_normal * (h0 + 0.02), ramp_basis)
	car_slope_free.can_sleep = false
	car_slope_free.set_controls(0.0, 0.0, 0.0)

	# Lane 4: parked sleep + wake + debug_draw idle check, plus two instances sharing `setup`.
	var car_sleep := _spawn_car(arena, setup, Vector3(-140.0, h0 + 0.02, 0.0))
	car_sleep.debug_draw = true
	car_sleep.set_controls(0.0, 0.0, 0.0, true)
	var sleep_events: Array[bool] = []
	car_sleep.sleep_changed.connect(func(asleep: bool) -> void: sleep_events.append(asleep))

	var car_two_a := _spawn_car(arena, setup, Vector3(-200.0, h0 + 0.02, 0.0))
	var car_two_b := _spawn_car(arena, setup, Vector3(-180.0, h0 + 0.02, 0.0))
	car_two_a.set_controls(0.0, 1.0, 0.0)
	car_two_b.set_controls(0.0, 1.0, 0.0)

	# Lane 5: lifecycle, freed visual wheel, NaN/INF input, and listener re-entrancy.
	var car_edge := _spawn_car(arena, setup, Vector3(240.0, h0 + 0.02, 0.0))
	var wheel_vis := Node3D.new()
	car_edge.add_child(wheel_vis)
	car_edge.wheel_nodes = [wheel_vis]
	var car_bad := Vehicle.new()
	var bad_setup := VehicleSetup.new()
	bad_setup.mass_kg = 1e38
	bad_setup.attach_height_m = -1e30
	bad_setup.anti_roll_stiffness_npm = 1e38
	bad_setup.engine_peak_torque_nm = 1e38
	bad_setup.max_steer_deg = INF
	var bad_gears := PackedFloat32Array()
	for _bg in 30:
		bad_gears.append(1e38)
	bad_gears[1] = -5.0
	bad_gears[2] = NAN
	bad_setup.gear_ratios = bad_gears
	bad_setup.tyre_peak_mu = -INF
	car_bad.setup = bad_setup
	car_bad.position = Vector3(540.0, 1.0, 0.0)
	arena.add_child(car_bad)
	car_bad.set_controls(NAN, INF, -INF)
	var bad_controls_sanitized := car_bad.throttle == 0.0 and car_bad.brake == 0.0 and car_bad.steer == 0.0
	var bad_gears_count := bad_setup.safe_gear_ratios().size()

	var reenter_events: Array[bool] = []
	var reenter_start_pos := Vector3(280.0, h0 + 0.02, 0.0)
	var car_reenter := _spawn_car(arena, setup, reenter_start_pos)
	car_reenter.sleep_changed.connect(func(asleep: bool) -> void:
		reenter_events.append(asleep)
		if asleep and reenter_events.size() == 1:
			car_reenter.wake()
			car_reenter.set_controls(0.5, 0.0, 0.0))

	# Lane 6: simultaneous throttle + brake/handbrake, low tyre_long_c (< 1.0), and roll_force_height_ratio = 0.0.
	var car_brake_th := _spawn_car(arena, setup, Vector3(320.0, h0 + 0.02, 0.0))
	car_brake_th.can_sleep = false
	car_brake_th.set_controls(0.0, 1.0, 0.0)

	var low_c_setup := setup.duplicate() as VehicleSetup
	low_c_setup.tyre_long_c = 0.75
	low_c_setup.engine_peak_torque_nm = 520.0
	var car_low_c := _spawn_car(arena, low_c_setup, Vector3(360.0, h0 + 0.02, 0.0))
	car_low_c.can_sleep = false
	car_low_c.set_controls(0.0, 1.0, 0.0)

	var roll0_setup := setup.duplicate() as VehicleSetup
	roll0_setup.roll_force_height_ratio = 0.0
	roll0_setup.suspension_rest_length_m = 0.60
	roll0_setup.suspension_travel_m = 0.40
	var h0_roll0 := roll0_setup.static_ride_height_m(gravity_mag)
	var car_roll0 := _spawn_car(arena, roll0_setup, Vector3(460.0, h0_roll0 + 0.02, 0.0))
	car_roll0.can_sleep = false
	car_roll0.set_controls(0.0, 1.0, 0.0)

	# Phase A: settle 0.6 s (36 ticks).
	var sleep_time := -1.0
	for settle_i in 36:
		await physics_frame
		if sleep_time < 0.0 and car_sleep.sleeping:
			sleep_time = float(settle_i + 1) * dt

	# Start tests.
	car_ab.set_controls(1.0, 0.0, 0.0)
	var ab_t := 0.0
	var ab_prev_v := 0.0
	var ab_zero_to_100 := -1.0
	var ab_braking := false
	var ab_brake_done := false
	var ab_brake_start_pos := Vector3.ZERO
	var ab_brake_start_mps := 0.0
	var ab_brake_dist := -1.0
	var ab_brake_reversed := false
	var ab_top_gear := 1
	var ab_samples: Array[Dictionary] = []

	var turn_points := PackedVector2Array()
	var turn_prev_yaw := atan2(car_turn.global_basis.z.x, car_turn.global_basis.z.z)
	var turn_yaw_accum := 0.0
	var turn_recording := false
	var turn_done := false
	var max_steer_rad := deg_to_rad(setup.max_steer_deg)

	car_flat.set_controls(1.0, 0.0, 0.0)
	var flat_phase := 0  # 0 accel, 1 left turn, 2 right reversal, 3 done
	var flat_phase_t := 0.0
	var flat_min_up_y := 1.0
	var flat_max_roll := 0.0
	var flat_left_max_roll := -999.0
	var flat_max_lat_g := 0.0
	var flat_finite := true
	var unloaded_stale_count := 0

	var bad_start_pos := car_bad.global_position
	car_bad.set_controls(0.7, 0.0, 0.3)

	var brake_th_start := car_brake_th.global_position
	car_brake_th.set_controls(1.0, 1.0, 0.0)
	var brake_th_max_speed := 0.0
	var brake_th_moved := 0.0
	var handbrake_rear_max_long := -INF
	var handbrake_sampled := false

	car_low_c.set_controls(1.0, 0.0, 0.0)
	var low_c_slip_ok := true
	var low_c_max_abs_slip := 0.0

	car_roll0.set_controls(1.0, 0.0, 0.0)
	var roll0_turning := false
	var roll0_turn_t := 0.0
	var roll0_max_abs_deg := 0.0
	var roll0_min_deg := 999.0

	var slope_anchor := Vector3.ZERO
	var slope_started := false
	var slope_max_drift := 0.0
	var slope_free_start := car_slope_free.global_position

	var sleep_check_ticks := 0
	var sleep_step_at_entry := car_sleep.step_count if sleep_time >= 0.0 else 0
	var sleep_asleep_steps := -1
	var sleep_debug_idle := (not car_sleep.is_processing()) if sleep_time >= 0.0 else false
	var sleep_woke := false
	var sleep_wake_start_pos := Vector3.ZERO
	var sleep_wake_ticks := 0

	car_two_a.set_controls(0.75, 0.0, 0.55)
	car_two_b.set_controls(0.0, 0.0, 0.0, true)
	var two_a_start := car_two_a.global_position
	var two_b_start := car_two_b.global_position
	var two_a_prev_yaw := atan2(car_two_a.global_basis.z.x, car_two_a.global_basis.z.z)
	var two_a_yaw_accum := 0.0

	var edge_reentered := false
	var edge_reenter_pos := Vector3(245.0, h0 + 0.02, 12.0)

	# Main 60 Hz loop (up to 840 ticks = 14.0 s).
	for tick in 840:
		await physics_frame
		var sim_t := float(tick + 1) * dt

		# Lane 0: 0-100 km/h and 100-0 km/h braking.
		var ab_v := car_ab.speed_mps
		ab_top_gear = maxi(ab_top_gear, car_ab.current_gear)
		if not ab_braking:
			ab_t += dt
			if tick % 15 == 0:
				var tel := car_ab.get_telemetry()
				ab_samples.append({
					"t": snappedf(ab_t, 0.01), "speed_kmh": snappedf(float(tel["speed_kmh"]), 0.1),
					"gear": int(tel["gear"]), "rpm": roundi(float(tel["rpm"])),
					"fl_comp": snappedf(float(tel["wheels"][0]["compression_m"]), 0.001),
					"fl_slip": snappedf(float(tel["wheels"][0]["slip_ratio"]), 0.001),
				})
			if ab_v >= TARGET_100_MPS:
				var frac := (TARGET_100_MPS - ab_prev_v) / maxf(ab_v - ab_prev_v, 1e-6)
				ab_zero_to_100 = (ab_t - dt) + clampf(frac, 0.0, 1.0) * dt
				ab_braking = true
				ab_brake_start_pos = car_ab.global_position
				ab_brake_start_mps = ab_v
				car_ab.set_controls(0.0, 1.0, 0.0)
			ab_prev_v = ab_v
		elif not ab_brake_done:
			if ab_v < -0.25:
				ab_brake_reversed = true
			if ab_v <= 0.05:
				ab_brake_dist = car_ab.global_position.distance_to(ab_brake_start_pos)
				ab_brake_done = true
				car_ab.set_controls(0.0, 1.0, 0.0, true)

		# Lane 1: low-speed turning circle (signed +Y yaw proves +steer turns left).
		if not turn_done:
			var turn_th := clampf((3.2 - car_turn.speed_mps) * 0.6, 0.0, 0.45)
			car_turn.set_controls(turn_th, 0.0, 1.0)
			var cur_yaw := atan2(car_turn.global_basis.z.x, car_turn.global_basis.z.z)
			var dyaw := wrapf(cur_yaw - turn_prev_yaw, -PI, PI)
			turn_prev_yaw = cur_yaw
			if car_turn.speed_mps >= 2.5 and absf(car_turn.current_steer_rad) >= max_steer_rad - 0.01:
				turn_yaw_accum += dyaw
				if not turn_recording and turn_yaw_accum >= deg_to_rad(30.0):
					turn_recording = true
					turn_yaw_accum = 0.0
				elif turn_recording:
					if tick % 3 == 0:
						turn_points.append(Vector2(car_turn.global_position.x, car_turn.global_position.z))
					if turn_yaw_accum >= deg_to_rad(345.0):
						turn_done = true
						car_turn.set_controls(0.0, 1.0, 0.0)

		# Lane 2: high-speed flat turn + reversal.
		if flat_phase < 3:
			if not car_flat.global_position.is_finite() or not car_flat.linear_velocity.is_finite():
				flat_finite = false
			var up_y := car_flat.global_basis.y.y
			flat_min_up_y = minf(flat_min_up_y, up_y)
			var signed_roll := rad_to_deg(atan2(-car_flat.global_basis.x.y, maxf(absf(up_y), 1e-4)))
			flat_max_roll = maxf(flat_max_roll, absf(signed_roll))
			var lat_g := absf(car_flat.speed_mps * car_flat.angular_velocity.y) / gravity_mag
			flat_max_lat_g = maxf(flat_max_lat_g, lat_g)
			var ft_tel := car_flat.get_telemetry()
			for w_info: Dictionary in ft_tel["wheels"]:
				if float(w_info["normal_force_n"]) <= 0.0:
					if float(w_info["long_force_n"]) != 0.0 or float(w_info["lat_force_n"]) != 0.0 \
							or float(w_info["slip_ratio"]) != 0.0 or float(w_info["slip_angle_deg"]) != 0.0:
						unloaded_stale_count += 1
			if flat_phase == 0 and car_flat.speed_mps >= 24.0:
				flat_phase = 1
				flat_phase_t = 0.0
				car_flat.set_controls(0.45, 0.0, 1.0)
			elif flat_phase == 1:
				flat_phase_t += dt
				if flat_phase_t > 0.25:
					flat_left_max_roll = maxf(flat_left_max_roll, signed_roll)
				if flat_phase_t >= 1.8:
					flat_phase = 2
					flat_phase_t = 0.0
					car_flat.set_controls(0.45, 0.0, -1.0)
			elif flat_phase == 2:
				flat_phase_t += dt
				if flat_phase_t >= 1.8:
					flat_phase = 3
					car_flat.set_controls(0.0, 1.0, 0.0)

		# Lane 3: 10-degree slope creep check (settle 0.4 s more -> measure 5.0 s awake).
		if not slope_started and sim_t >= 0.4:
			slope_started = true
			slope_anchor = car_slope.global_position
		elif slope_started and sim_t <= 5.4:
			slope_max_drift = maxf(slope_max_drift, car_slope.global_position.distance_to(slope_anchor))

		# Lane 4: sleep -> 60 zero-cost ticks -> wake and accelerate.
		if sleep_time < 0.0 and car_sleep.sleeping:
			sleep_time = 0.6 + sim_t
			sleep_step_at_entry = car_sleep.step_count
			sleep_debug_idle = not car_sleep.is_processing()
		elif sleep_time >= 0.0 and sleep_asleep_steps < 0:
			sleep_check_ticks += 1
			if sleep_check_ticks == 60:
				sleep_asleep_steps = car_sleep.step_count - sleep_step_at_entry
				sleep_debug_idle = sleep_debug_idle and not car_sleep.is_processing()
				sleep_wake_start_pos = car_sleep.global_position
				car_sleep.set_controls(0.65, 0.0, 0.0, false)
		elif sleep_asleep_steps >= 0 and sleep_wake_ticks < 60:
			sleep_wake_ticks += 1
			if not car_sleep.sleeping:
				sleep_woke = true

		# Lane 4B: two instances sharing setup; drive car_two_a for 2.5 s (~90 deg left arc) then brake cleanly.
		var two_a_yaw := atan2(car_two_a.global_basis.z.x, car_two_a.global_basis.z.z)
		two_a_yaw_accum += wrapf(two_a_yaw - two_a_prev_yaw, -PI, PI)
		two_a_prev_yaw = two_a_yaw
		if tick == 150:
			car_two_a.set_controls(0.0, 1.0, 0.0, true)

		# Lane 5: edge cases (free visual wheel at tick 10, exit+re-enter tree at tick 40, stop car_bad at tick 180).
		if tick == 10 and is_instance_valid(wheel_vis):
			wheel_vis.free()
			car_edge.set_controls(0.5, 0.0, 0.0)
		if tick == 180:
			car_bad.set_controls(0.0, 1.0, 0.0, true)
		if tick == 40 and not edge_reentered:
			edge_reentered = true
			arena.remove_child(car_edge)
			car_edge.position = edge_reenter_pos
			car_edge.linear_velocity = Vector3.ZERO
			car_edge.angular_velocity = Vector3.ZERO
			arena.add_child(car_edge)
			car_edge.set_controls(0.6, 0.0, 0.0)

		# Lane 6: throttle+brake hold (0..60), accel (60..140), handbrake+throttle (140..170).
		if tick < 60:
			brake_th_max_speed = maxf(brake_th_max_speed, absf(car_brake_th.speed_mps))
			brake_th_moved = maxf(brake_th_moved, car_brake_th.global_position.distance_to(brake_th_start))
		elif tick == 60:
			car_brake_th.set_controls(1.0, 0.0, 0.0, false)
		elif tick == 140:
			car_brake_th.set_controls(1.0, 0.0, 0.0, true)
		elif tick > 142 and tick < 170 and car_brake_th.speed_mps > 2.0:
			var bt_tel := car_brake_th.get_telemetry()
			handbrake_sampled = true
			for rw in [2, 3]:
				handbrake_rear_max_long = maxf(handbrake_rear_max_long, float(bt_tel["wheels"][rw]["long_force_n"]))
		elif tick == 170:
			car_brake_th.set_controls(0.0, 1.0, 0.0, true)

		# Lane 6B: low tyre_long_c = 0.75 slip stability under full throttle then full brake.
		if tick < 150:
			if tick == 90:
				car_low_c.set_controls(0.0, 1.0, 0.0)
			var lc_tel := car_low_c.get_telemetry()
			for w_info: Dictionary in lc_tel["wheels"]:
				var sr := float(w_info["slip_ratio"])
				if not is_finite(sr) or absf(sr) > 2.001:
					low_c_slip_ok = false
				low_c_max_abs_slip = maxf(low_c_max_abs_slip, absf(sr))
				if tick < 90 and sr < -1e-4:
					low_c_slip_ok = false
				elif tick > 92 and car_low_c.speed_mps > 1.0 and sr > 1e-4:
					low_c_slip_ok = false
		elif tick == 150:
			car_low_c.set_controls(0.0, 1.0, 0.0, true)

		# Lane 6C: roll_force_height_ratio = 0.0 should produce near-zero roll (never inward motorcycle roll).
		if not roll0_turning and car_roll0.speed_mps >= 16.0:
			roll0_turning = true
			car_roll0.set_controls(0.45, 0.0, 0.8)
		elif roll0_turning and roll0_turn_t < 1.5:
			roll0_turn_t += dt
			var r0 := rad_to_deg(atan2(-car_roll0.global_basis.x.y, maxf(absf(car_roll0.global_basis.y.y), 1e-4)))
			roll0_max_abs_deg = maxf(roll0_max_abs_deg, absf(r0))
			roll0_min_deg = minf(roll0_min_deg, r0)
			if roll0_turn_t >= 1.5:
				car_roll0.set_controls(0.0, 1.0, 0.0, true)

	var turn_fit := _fit_circle_diameter(turn_points)
	var slope_free_disp := car_slope_free.global_position.distance_to(slope_free_start)
	var out := {
		"accel_brake": {
			"zero_to_100_s": ab_zero_to_100,
			"predicted_zero_to_100_s": setup.predicted_zero_to_100_s(gravity_mag),
			"braking_distance_m": ab_brake_dist,
			"brake_start_speed_kmh": ab_brake_start_mps * 3.6,
			"predicted_braking_from_start_m": setup.predicted_braking_distance_m(ab_brake_start_mps * 3.6, gravity_mag),
			"predicted_braking_100_m": setup.predicted_braking_distance_m(100.0, gravity_mag),
			"brake_reversed": ab_brake_reversed,
			"top_gear": ab_top_gear,
			"samples": ab_samples,
		},
		"turning_circle": {
			"diameter_m": turn_fit["diameter_m"],
			"bbox_diameter_m": turn_fit["bbox_diameter_m"],
			"predicted_diameter_m": setup.predicted_turning_circle_m(),
			"sample_count": turn_points.size(),
			"yaw_sweep_deg": rad_to_deg(turn_yaw_accum),
			"completed": turn_done,
		},
		"flat_turn": {
			"min_up_y": flat_min_up_y,
			"max_roll_deg": flat_max_roll,
			"left_turn_outward_roll_deg": flat_left_max_roll,
			"max_lat_g": flat_max_lat_g,
			"flipped": flat_min_up_y <= 0.5,
			"finite": flat_finite,
			"unloaded_stale_count": unloaded_stale_count,
		},
		"slope_10deg": {
			"max_drift_m": slope_max_drift,
			"end_drift_m": car_slope.global_position.distance_to(slope_anchor),
			"awake_steps": car_slope.step_count,
			"unbraked_roll_m": slope_free_disp,
		},
		"sleep_wake": {
			"slept": sleep_time >= 0.0,
			"time_to_sleep_s": sleep_time,
			"asleep_steps_in_60_ticks": sleep_asleep_steps,
			"debug_idle_while_asleep": sleep_debug_idle,
			"woke_on_throttle": sleep_woke,
			"moved_after_wake_m": car_sleep.global_position.distance_to(sleep_wake_start_pos),
			"sleep_events": sleep_events,
		},
		"two_instances": {
			"a_moved_m": car_two_a.global_position.distance_to(two_a_start),
			"a_dx_m": car_two_a.global_position.x - two_a_start.x,
			"a_yaw_deg": rad_to_deg(two_a_yaw_accum),
			"a_turned_left": car_two_a.global_position.x < two_a_start.x - 1.0 and two_a_yaw_accum > deg_to_rad(25.0),
			"b_moved_m": car_two_b.global_position.distance_to(two_b_start),
			"b_sleeping": car_two_b.sleeping,
		},
		"edge_cases": {
			"reentered_finite": car_edge.global_position.is_finite() and car_edge.linear_velocity.is_finite(),
			"reentered_moved_from_new_spot_m": car_edge.global_position.distance_to(edge_reenter_pos),
			"reentered_stayed_near_new_lane": absf(car_edge.global_position.x - edge_reenter_pos.x) < 10.0,
			"bad_setup_finite": car_bad.global_position.is_finite() and car_bad.linear_velocity.is_finite(),
			"bad_controls_sanitized": bad_controls_sanitized,
			"bad_gears_count": bad_gears_count,
			"bad_moved_m": car_bad.global_position.distance_to(bad_start_pos),
			"reenter_signal_events": reenter_events,
			"reenter_awake": not car_reenter.sleeping,
			"reenter_moved_m": car_reenter.global_position.distance_to(reenter_start_pos),
			"brake_throttle_max_speed_mps": brake_th_max_speed,
			"brake_throttle_moved_m": brake_th_moved,
			"handbrake_sampled": handbrake_sampled,
			"handbrake_rear_max_long_n": handbrake_rear_max_long,
			"low_c_slip_ok": low_c_slip_ok,
			"low_c_max_abs_slip": low_c_max_abs_slip,
			"roll0_turned": roll0_turning,
			"roll0_max_abs_deg": roll0_max_abs_deg,
			"roll0_min_deg": roll0_min_deg,
		},
	}
	arena.queue_free()
	await process_frame
	return out


func _check_determinism(setup: VehicleSetup) -> Dictionary:
	var runs: Array[Dictionary] = []
	for _run_i in 2:
		var arena := _make_arena()
		var h0 := setup.static_ride_height_m()
		var car := _spawn_car(arena, setup, Vector3(0.0, h0 + 0.02, 0.0))
		car.can_sleep = false
		car.set_controls(0.0, 1.0, 0.0)
		for _s in 20:
			await physics_frame
		car.set_controls(0.85, 0.0, 0.35)
		for _t in 60:
			await physics_frame
		car.set_controls(0.0, 0.8, -0.2)
		for _b in 30:
			await physics_frame
		var tel := car.get_telemetry()
		runs.append({
			"pos": car.global_position, "speed": car.speed_mps,
			"rpm": car.engine_rpm, "gear": car.current_gear,
			"fl_comp": float(tel["wheels"][0]["compression_m"]),
		})
		arena.queue_free()
		await process_frame
	var a := runs[0]
	var b := runs[1]
	return {
		"pos_diff_m": (a["pos"] as Vector3).distance_to(b["pos"] as Vector3),
		"speed_diff_mps": absf(float(a["speed"]) - float(b["speed"])),
		"rpm_diff": absf(float(a["rpm"]) - float(b["rpm"])),
		"gear_match": int(a["gear"]) == int(b["gear"]),
		"comp_diff_m": absf(float(a["fl_comp"]) - float(b["fl_comp"])),
	}


func _check_clock_rates(setup: VehicleSetup) -> Dictionary:
	var prev_hz := Engine.physics_ticks_per_second
	var prev_max := Engine.max_physics_steps_per_frame
	var out := {}
	for hz: int in [30, 144]:
		Engine.physics_ticks_per_second = hz
		Engine.max_physics_steps_per_frame = maxi(16, int(float(hz) / 10.0))
		var arena := _make_arena()
		var h0 := setup.static_ride_height_m()
		var car := _spawn_car(arena, setup, Vector3(0.0, h0 + 0.02, 0.0))
		car.can_sleep = false
		car.set_controls(0.0, 1.0, 0.0)
		var settle_ticks := maxi(10, roundi(0.4 * float(hz)))
		for _s in settle_ticks:
			await physics_frame
		car.set_controls(0.9, 0.0, 0.25)
		var drive_ticks := roundi(1.2 * float(hz))
		var max_roll := 0.0
		var finite := true
		for _d in drive_ticks:
			await physics_frame
			if not car.global_position.is_finite() or not car.linear_velocity.is_finite():
				finite = false
			var r_deg := absf(rad_to_deg(atan2(-car.global_basis.x.y, maxf(absf(car.global_basis.y.y), 1e-4))))
			max_roll = maxf(max_roll, r_deg)
		out["hz_%d" % hz] = {
			"speed_mps": car.speed_mps,
			"max_roll_deg": max_roll,
			"up_y": car.global_basis.y.y,
			"finite": finite,
		}
		arena.queue_free()
		await process_frame
	Engine.physics_ticks_per_second = prev_hz
	Engine.max_physics_steps_per_frame = prev_max
	return out


func _check_performance(setup: VehicleSetup) -> Dictionary:
	var arena := _make_arena()
	var h0 := setup.static_ride_height_m()

	# 1. Single driving vehicle (30 warmup + 120 measured ticks).
	var solo := _spawn_car(arena, setup, Vector3(0.0, h0 + 0.02, 0.0))
	solo.can_sleep = false
	solo.set_controls(0.75, 0.0, 0.25)
	for _w in 30:
		await physics_frame
	var solo_ms := PackedFloat32Array()
	for _m in 120:
		await physics_frame
		solo_ms.append(float(solo.last_step_usec) / 1000.0)
	solo.queue_free()
	await process_frame

	# 2. Single asleep vehicle (0 steps over 60 ticks).
	var sleeper := _spawn_car(arena, setup, Vector3(0.0, h0 + 0.02, 0.0))
	sleeper.set_controls(0.0, 0.0, 0.0, true)
	for _wait in 120:
		await physics_frame
		if sleeper.sleeping:
			break
	var asleep_start := sleeper.step_count
	for _idle in 60:
		await physics_frame
	var asleep_steps := sleeper.step_count - asleep_start
	var sleeper_is_asleep := sleeper.sleeping
	sleeper.queue_free()
	await process_frame

	# 3. 40 driving vehicles sharing one `AaaVehicleSetup` (30 warmup + 120 measured ticks).
	var mem_before := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var fleet: Array[Vehicle] = []
	for idx in 40:
		var gx := float(idx % 5) * 45.0
		var gz := float(floori(float(idx) / 5.0)) * 45.0
		var c := _spawn_car(arena, setup, Vector3(gx, h0 + 0.02, gz))
		c.can_sleep = false
		var th := 0.45 + 0.40 * (float(idx % 5) / 4.0)
		var st := -0.25 + 0.50 * (float(idx % 7) / 6.0)
		c.set_controls(th, 0.0, st)
		fleet.append(c)
	for _fw in 30:
		await physics_frame
	var mem_after := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var batch_ms := PackedFloat32Array()
	var active_steps_before := 0
	for c in fleet:
		active_steps_before += c.step_count
	for _fm in 120:
		await physics_frame
		var tick_usec := 0
		for c in fleet:
			tick_usec += c.last_step_usec
		batch_ms.append(float(tick_usec) / 1000.0)
	var active_steps_after := 0
	for c in fleet:
		active_steps_after += c.step_count
	var mem_after_drive := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	arena.queue_free()
	await process_frame

	var solo_stats := _percentiles(solo_ms)
	var batch_stats := _percentiles(batch_ms)
	return {
		"single_median_ms": solo_stats["median"],
		"single_p95_ms": solo_stats["p95"],
		"single_max_ms": solo_stats["max"],
		"asleep": sleeper_is_asleep,
		"asleep_steps": asleep_steps,
		"asleep_cpu_ms": 0.0 if asleep_steps == 0 else -1.0,
		"batch40_median_ms": batch_stats["median"],
		"batch40_p95_ms": batch_stats["p95"],
		"batch40_max_ms": batch_stats["max"],
		"batch40_per_vehicle_median_ms": float(batch_stats["median"]) / 40.0,
		"batch40_active_steps": active_steps_after - active_steps_before,
		"batch40_memory_bytes": maxi(0, mem_after - mem_before),
		"batch40_drive_memory_delta_bytes": mem_after_drive - mem_after,
	}


static func _percentiles(values: PackedFloat32Array) -> Dictionary:
	if values.is_empty():
		return {"median": 0.0, "p95": 0.0, "max": 0.0}
	var sorted := values.duplicate()
	sorted.sort()
	var n := sorted.size()
	return {
		"median": float(sorted[n >> 1]),
		"p95": float(sorted[mini(n - 1, int(float(n) * 0.95))]),
		"max": float(sorted[n - 1]),
	}


## Kasa algebraic least-squares circle fit on 2D samples `(x, z)` plus axis-aligned bounding-box diameter.
static func _fit_circle_diameter(pts: PackedVector2Array) -> Dictionary:
	var n := pts.size()
	if n < 3:
		return {"diameter_m": 0.0, "bbox_diameter_m": 0.0}
	var min_x := INF
	var max_x := -INF
	var min_y := INF
	var max_y := -INF
	var sx := 0.0
	var sy := 0.0
	for p in pts:
		min_x = minf(min_x, p.x)
		max_x = maxf(max_x, p.x)
		min_y = minf(min_y, p.y)
		max_y = maxf(max_y, p.y)
		sx += p.x
		sy += p.y
	var mx := sx / float(n)
	var my := sy / float(n)
	var suu := 0.0
	var suv := 0.0
	var svv := 0.0
	var suuu := 0.0
	var svvv := 0.0
	var suvv := 0.0
	var svuu := 0.0
	for p in pts:
		var u := p.x - mx
		var v := p.y - my
		var uu := u * u
		var vv := v * v
		suu += uu
		suv += u * v
		svv += vv
		suuu += uu * u
		svvv += vv * v
		suvv += u * vv
		svuu += v * uu
	var det := suu * svv - suv * suv
	var bbox_d := ((max_x - min_x) + (max_y - min_y)) * 0.5
	if absf(det) < 1e-9:
		return {"diameter_m": bbox_d, "bbox_diameter_m": bbox_d}
	var rhs1 := 0.5 * (suuu + suvv)
	var rhs2 := 0.5 * (svvv + svuu)
	var uc := (rhs1 * svv - rhs2 * suv) / det
	var vc := (suu * rhs2 - suv * rhs1) / det
	var r_sum := 0.0
	for p in pts:
		r_sum += Vector2(p.x - (mx + uc), p.y - (my + vc)).length()
	return {"diameter_m": 2.0 * (r_sum / float(n)), "bbox_diameter_m": bbox_d}
