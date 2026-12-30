class_name AaaVehicleSetup
extends Resource
## Shared physical configuration for `AaaVehicle`: chassis geometry, suspension, anti-roll bars, Pacejka tyres,
## powertrain, brakes, aerodynamics, and sleep thresholds.
##
## One `AaaVehicleSetup` resource can be shared across any number of `AaaVehicle` instances (all state is read-only
## during simulation). Analytical prediction methods (`predicted_zero_to_100_s`, `predicted_braking_distance_m`,
## `predicted_turning_circle_m`) compute independent performance figures directly from the setup's physical parameters.

const AIR_DENSITY_KG_M3 := 1.225
const DEFAULT_GRAVITY_MPS2 := 9.8
const DEFAULT_GEARS := [3.45, 2.05, 1.42, 1.05, 0.84, 0.69]

## Total vehicle mass in kilograms.
@export_range(50.0, 50000.0, 10.0, "or_greater") var mass_kg: float = 1500.0
## Distance between front and rear axles in metres.
@export_range(0.5, 12.0, 0.05) var wheelbase_m: float = 2.70
## Distance between left and right wheel centres in metres.
@export_range(0.4, 4.0, 0.02) var track_width_m: float = 1.56
## Height of the centre of mass above the road at static ride height, in metres.
@export_range(0.15, 3.0, 0.01) var center_of_mass_height_m: float = 0.45
## Longitudinal centre-of-mass offset from wheelbase midpoint in metres (negative = front-heavy, positive = rear-heavy).
@export_range(-1.5, 1.5, 0.01) var center_of_mass_z_offset_m: float = 0.0
## Local Y coordinate of the suspension top mount in body space, in metres.
@export_range(-0.5, 1.5, 0.01) var attach_height_m: float = 0.14

## Rolling radius of each wheel in metres.
@export_range(0.08, 1.5, 0.01) var wheel_radius_m: float = 0.34
## Maximum equivalent bicycle steering angle at the front axle, in degrees.
@export_range(1.0, 75.0, 0.5) var max_steer_deg: float = 32.0
## Ackermann steering geometry blend (0 = parallel front wheels, 1 = full Ackermann).
@export_range(0.0, 1.0, 0.05) var ackermann_factor: float = 1.0
## Steering angular rate limit in radians per second.
@export_range(0.5, 40.0, 0.5) var steer_rate_rad_s: float = 6.0

## Fully extended suspension strut length from mount to wheel hub, in metres.
@export_range(0.08, 1.5, 0.01) var suspension_rest_length_m: float = 0.36
## Usable suspension compression travel from full droop to bumpstop, in metres.
@export_range(0.04, 1.0, 0.01) var suspension_travel_m: float = 0.24
## Undamped natural ride frequency in Hz (sets spring stiffness from corner mass).
@export_range(0.5, 5.0, 0.05) var spring_frequency_hz: float = 1.8
## Suspension damping ratio relative to critical damping (0.3..0.7 typical).
@export_range(0.05, 1.5, 0.02) var damping_ratio: float = 0.45
## Anti-roll bar stiffness per axle in N/m of left-right compression difference.
@export_range(0.0, 200000.0, 500.0, "or_greater") var anti_roll_stiffness_npm: float = 18000.0
## Where lateral tyre force acts between CoM height (0.0) and ground patch (1.0); models roll-centre geometry.
@export_range(0.0, 1.0, 0.05) var roll_force_height_ratio: float = 0.55

## Peak tyre-road friction coefficient (dimensionless; dry asphalt ~1.0..1.1).
@export_range(0.05, 3.0, 0.02) var tyre_peak_mu: float = 1.05
## Pacejka longitudinal stiffness factor B.
@export_range(1.0, 30.0, 0.5) var tyre_long_b: float = 12.0
## Pacejka longitudinal shape factor C.
@export_range(0.5, 2.5, 0.05) var tyre_long_c: float = 1.65
## Pacejka longitudinal curvature factor E.
@export_range(-2.0, 1.0, 0.05) var tyre_long_e: float = 0.0
## Pacejka lateral stiffness factor B (with slip angle in radians).
@export_range(1.0, 30.0, 0.5) var tyre_lat_b: float = 12.0
## Pacejka lateral shape factor C.
@export_range(0.5, 2.5, 0.05) var tyre_lat_c: float = 1.45
## Pacejka lateral curvature factor E.
@export_range(-2.0, 1.0, 0.05) var tyre_lat_e: float = 0.0

## Peak engine crankshaft torque in N*m.
@export_range(10.0, 5000.0, 5.0, "or_greater") var engine_peak_torque_nm: float = 340.0
## Engine idle speed in revolutions per minute.
@export_range(300.0, 3000.0, 50.0) var idle_rpm: float = 900.0
## Engine speed at peak torque in revolutions per minute.
@export_range(1000.0, 12000.0, 100.0) var peak_torque_rpm: float = 4200.0
## Engine redline in revolutions per minute.
@export_range(2000.0, 18000.0, 100.0) var redline_rpm: float = 6800.0
## Automatic transmission upshift threshold in RPM.
@export_range(1500.0, 17500.0, 100.0) var shift_up_rpm: float = 6400.0
## Automatic transmission downshift threshold in RPM.
@export_range(800.0, 10000.0, 100.0) var shift_down_rpm: float = 2600.0
## Torque-cut duration during an automatic gear change, in seconds.
@export_range(0.0, 1.0, 0.01) var shift_time_s: float = 0.18
## Forward gear ratios (1st gear through top gear).
@export var gear_ratios: PackedFloat32Array = PackedFloat32Array([3.45, 2.05, 1.42, 1.05, 0.84, 0.69])
## Reverse gear ratio (positive magnitude).
@export_range(0.5, 10.0, 0.05) var reverse_ratio: float = 3.20
## Differential final-drive ratio.
@export_range(1.0, 10.0, 0.05) var final_drive: float = 3.70
## Mechanical drivetrain efficiency (0..1).
@export_range(0.2, 1.0, 0.01) var drivetrain_efficiency: float = 0.90
## Rear-axle drive torque share (0.0 = FWD, 0.5 = AWD, 1.0 = RWD).
@export_range(0.0, 1.0, 0.05) var drive_bias: float = 0.50
## Closed-throttle engine braking torque at the crankshaft, in N*m.
@export_range(0.0, 300.0, 5.0) var engine_brake_torque_nm: float = 25.0

## Total maximum service brake force across all four wheels, in Newtons.
@export_range(500.0, 200000.0, 500.0, "or_greater") var max_brake_force_n: float = 22000.0
## Front-axle share of total braking force (0..1).
@export_range(0.1, 0.9, 0.02) var brake_bias: float = 0.65
## Prevents wheel lockup under hard braking so tyres hold peak Pacejka grip.
@export var abs_enabled: bool = true
## Aerodynamic drag coefficient Cd (dimensionless).
@export_range(0.0, 2.0, 0.01) var drag_coefficient: float = 0.30
## Reference frontal area in square metres.
@export_range(0.1, 15.0, 0.05) var frontal_area_m2: float = 2.20
## Tyre rolling resistance coefficient Crr (dimensionless).
@export_range(0.0, 0.2, 0.001) var rolling_resistance: float = 0.015

## Automatically holds the vehicle stationary at rest with zero throttle (prevents slope creep).
@export var hill_hold_enabled: bool = true
## Linear speed threshold below which a parked vehicle may enter sleep, in m/s.
@export_range(0.005, 0.5, 0.005) var sleep_linear_speed_mps: float = 0.06
## Angular speed threshold below which a parked vehicle may enter sleep, in rad/s.
@export_range(0.005, 0.5, 0.005) var sleep_angular_speed_rps: float = 0.06
## Continuous still time required before putting a parked vehicle to sleep, in seconds.
@export_range(0.1, 5.0, 0.05) var sleep_delay_s: float = 0.45


## Returns `v` when finite, otherwise `fallback`.
static func finite_float(v: float, fallback: float) -> float:
	return v if is_finite(v) else fallback


## Normalized Pacejka Magic Formula (peak magnitude 1.0 for D = 1.0): `sin(C * atan(B*x - E*(B*x - atan(B*x))))`.
static func pacejka(x: float, b: float, c: float, e: float) -> float:
	if not is_finite(x):
		return 0.0
	var bx := b * x
	return sin(c * atan(bx - e * (bx - atan(bx))))


## Returns sanitized positive forward gear ratios (at most 16 gears in [0.1, 20.0]), falling back to `DEFAULT_GEARS`.
func safe_gear_ratios() -> PackedFloat32Array:
	var out := PackedFloat32Array()
	for r: float in gear_ratios:
		if is_finite(r) and r >= 0.1 and r <= 20.0:
			out.append(r)
			if out.size() >= 16:
				break
	if out.is_empty():
		for r: float in DEFAULT_GEARS:
			out.append(r)
	return out


## Per-corner spring stiffness in N/m derived from `mass_kg` and `spring_frequency_hz`.
func spring_stiffness_npm() -> float:
	var m := clampf(finite_float(mass_kg, 1500.0), 50.0, 50000.0)
	var freq := clampf(finite_float(spring_frequency_hz, 1.8), 0.5, 5.0)
	var omega := TAU * freq
	return (m * 0.25) * omega * omega


## Per-corner suspension damping coefficient in N*s/m derived from `spring_stiffness_npm()` and `damping_ratio`.
func damper_rate_nspm() -> float:
	var m := clampf(finite_float(mass_kg, 1500.0), 50.0, 50000.0)
	var k := spring_stiffness_npm()
	var zeta := clampf(finite_float(damping_ratio, 0.45), 0.05, 1.5)
	return 2.0 * zeta * sqrt(k * m * 0.25)


## Height of the body origin above flat ground at static equilibrium, in metres.
func static_ride_height_m(gravity_mps2: float = DEFAULT_GRAVITY_MPS2) -> float:
	var g := clampf(finite_float(gravity_mps2, DEFAULT_GRAVITY_MPS2), 0.1, 100.0)
	var m := clampf(finite_float(mass_kg, 1500.0), 50.0, 50000.0)
	var rest := clampf(finite_float(suspension_rest_length_m, 0.36), 0.08, 1.5)
	var travel := clampf(finite_float(suspension_travel_m, 0.24), 0.04, rest)
	var radius := clampf(finite_float(wheel_radius_m, 0.34), 0.08, 1.5)
	var attach_y := clampf(finite_float(attach_height_m, 0.14), -0.5, 1.5)
	var sag := clampf((m * 0.25 * g) / spring_stiffness_npm(), 0.0, travel * 0.85)
	return maxf(0.1, (rest - sag) + radius - attach_y)


## Smooth engine crankshaft torque curve in N*m at `rpm`.
func engine_torque_nm(rpm: float) -> float:
	var r := finite_float(rpm, 900.0)
	var peak := clampf(finite_float(engine_peak_torque_nm, 340.0), 10.0, 5000.0)
	var idle := clampf(finite_float(idle_rpm, 900.0), 300.0, 3000.0)
	var red := clampf(finite_float(redline_rpm, 6800.0), idle + 1000.0, 18000.0)
	var pk_rpm := clampf(finite_float(peak_torque_rpm, 4200.0), idle + 200.0, red - 200.0)
	if r <= idle:
		return peak * 0.72
	if r <= pk_rpm:
		var u := (r - idle) / (pk_rpm - idle)
		return peak * (0.72 + 0.28 * (2.0 * u - u * u))
	if r <= red:
		var u := (r - pk_rpm) / (red - pk_rpm)
		return peak * (1.0 - 0.20 * u * u)
	var over := clampf((r - red) / 250.0, 0.0, 1.0)
	return peak * 0.80 * (1.0 - over)


## Analytical turning circle diameter (chassis centreline) in metres from Ackermann wheelbase geometry.
func predicted_turning_circle_m() -> float:
	var l := clampf(finite_float(wheelbase_m, 2.70), 0.5, 12.0)
	var steer_rad := deg_to_rad(clampf(finite_float(max_steer_deg, 32.0), 1.0, 75.0))
	var r_rear := l / tan(steer_rad)
	var half_l := l * 0.5
	return 2.0 * sqrt(r_rear * r_rear + half_l * half_l)


## Analytical braking distance in metres from `from_speed_kmh` to rest, including ABS/brake-cap, rolling resistance,
## and quadratic aerodynamic drag.
func predicted_braking_distance_m(from_speed_kmh: float = 100.0, gravity_mps2: float = DEFAULT_GRAVITY_MPS2) -> float:
	var v0 := clampf(finite_float(from_speed_kmh, 100.0), 0.0, 1000.0) / 3.6
	if v0 <= 1e-4:
		return 0.0
	var g := clampf(finite_float(gravity_mps2, DEFAULT_GRAVITY_MPS2), 0.1, 100.0)
	var m := clampf(finite_float(mass_kg, 1500.0), 50.0, 50000.0)
	var l := clampf(finite_float(wheelbase_m, 2.70), 0.5, 12.0)
	var h := clampf(finite_float(center_of_mass_height_m, 0.45), 0.1, minf(3.0, l))
	var z_com := clampf(finite_float(center_of_mass_z_offset_m, 0.0), -l * 0.4, l * 0.4)
	var mu := clampf(finite_float(tyre_peak_mu, 1.05), 0.05, 3.0)
	var mu_eff := mu if abs_enabled else mu * absf(pacejka(-1.0, clampf(finite_float(tyre_long_b, 12.0), 1.0, 30.0),
			clampf(finite_float(tyre_long_c, 1.65), 0.5, 2.5), clampf(finite_float(tyre_long_e, 0.0), -2.0, 1.0)))
	var max_bf := clampf(finite_float(max_brake_force_n, 22000.0), 500.0, 200000.0)
	var bias := clampf(finite_float(brake_bias, 0.65), 0.1, 0.9)
	var crr := clampf(finite_float(rolling_resistance, 0.015), 0.0, 0.2)
	var k_aero := 0.5 * AIR_DENSITY_KG_M3 * clampf(finite_float(drag_coefficient, 0.30), 0.0, 2.0) * clampf(
			finite_float(frontal_area_m2, 2.20), 0.1, 15.0) / m
	# Solve quasi-static deceleration with forward weight transfer (6 fixed-point iterations converge to 1e-7).
	var a_b := mu_eff * g
	for _iter in 6:
		var transfer := m * a_b * h / l
		var n_front := maxf(0.0, m * g * (0.5 - z_com / l) + transfer)
		var n_rear := maxf(0.0, m * g * (0.5 + z_com / l) - transfer)
		var f_front := minf(max_bf * bias, mu_eff * n_front)
		var f_rear := minf(max_bf * (1.0 - bias), mu_eff * n_rear)
		a_b = (f_front + f_rear) / m + crr * g
	if a_b <= 1e-4:
		return INF
	if k_aero <= 1e-9:
		return (v0 * v0) / (2.0 * a_b)
	return log(1.0 + (k_aero / a_b) * v0 * v0) / (2.0 * k_aero)


## Analytical 0 to 100 km/h time in seconds by integrating the longitudinal powertrain, traction, and drag ODE.
func predicted_zero_to_100_s(gravity_mps2: float = DEFAULT_GRAVITY_MPS2) -> float:
	var g := clampf(finite_float(gravity_mps2, DEFAULT_GRAVITY_MPS2), 0.1, 100.0)
	var m := clampf(finite_float(mass_kg, 1500.0), 50.0, 50000.0)
	var l := clampf(finite_float(wheelbase_m, 2.70), 0.5, 12.0)
	var h := clampf(finite_float(center_of_mass_height_m, 0.45), 0.1, minf(3.0, l))
	var z_com := clampf(finite_float(center_of_mass_z_offset_m, 0.0), -l * 0.4, l * 0.4)
	var radius := clampf(finite_float(wheel_radius_m, 0.34), 0.08, 1.5)
	var mu := clampf(finite_float(tyre_peak_mu, 1.05), 0.05, 3.0)
	var gears := safe_gear_ratios()
	var fd := clampf(finite_float(final_drive, 3.70), 0.5, 10.0)
	var eff := clampf(finite_float(drivetrain_efficiency, 0.90), 0.2, 1.0)
	var bias := clampf(finite_float(drive_bias, 0.50), 0.0, 1.0)
	var idle := clampf(finite_float(idle_rpm, 900.0), 300.0, 3000.0)
	var red := clampf(finite_float(redline_rpm, 6800.0), idle + 1000.0, 18000.0)
	var up_rpm := clampf(finite_float(shift_up_rpm, 6400.0), idle + 500.0, red)
	var shift_s := clampf(finite_float(shift_time_s, 0.18), 0.0, 1.0)
	var crr := clampf(finite_float(rolling_resistance, 0.015), 0.0, 0.2)
	var aero_c := 0.5 * AIR_DENSITY_KG_M3 * clampf(finite_float(drag_coefficient, 0.30), 0.0, 2.0) * clampf(
			finite_float(frontal_area_m2, 2.20), 0.1, 15.0)
	var target_v := 100.0 / 3.6
	var dt := 1.0 / 120.0
	var v := 0.0
	var t := 0.0
	var gear_idx := 0
	var shift_rem := 0.0
	var prev_a := 0.0
	for _step in 7200:  # up to 60 s
		var ratio := gears[gear_idx]
		var rpm := clampf(maxf(idle, (v / radius) * ratio * fd * (60.0 / TAU)), idle, red + 250.0)
		if shift_rem <= 0.0 and gear_idx + 1 < gears.size() and rpm >= up_rpm:
			gear_idx += 1
			shift_rem = shift_s
		var f_drive := 0.0
		if shift_rem > 0.0:
			shift_rem = maxf(0.0, shift_rem - dt)
		else:
			var f_total := engine_torque_nm(rpm) * ratio * fd * eff / radius
			var transfer := m * prev_a * h / l
			var n_front := maxf(0.0, m * g * (0.5 - z_com / l) - transfer)
			var n_rear := maxf(0.0, m * g * (0.5 + z_com / l) + transfer)
			f_drive = minf(f_total * (1.0 - bias), mu * n_front) + minf(f_total * bias, mu * n_rear)
		var f_net := f_drive - crr * m * g - aero_c * v * v
		var a := f_net / m
		prev_a = maxf(a, 0.0)
		var v_next := v + a * dt
		if v_next >= target_v:
			var frac := (target_v - v) / maxf(v_next - v, 1e-6)
			return t + frac * dt
		v = maxf(0.0, v_next)
		t += dt
	return INF


## Summary of the setup's analytical performance figures (seconds, metres, metres).
func performance_figures(gravity_mps2: float = DEFAULT_GRAVITY_MPS2) -> Dictionary:
	return {
		"zero_to_100_s": predicted_zero_to_100_s(gravity_mps2),
		"braking_100_0_m": predicted_braking_distance_m(100.0, gravity_mps2),
		"turning_circle_m": predicted_turning_circle_m(),
		"static_ride_height_m": static_ride_height_m(gravity_mps2),
	}
