extends SceneTree
## Headless verification harness for `addons/aaa_camera/` (`tests/test_gameplay_camera.py`):
##
##     godot --headless --path game --script res://addons/aaa_camera/camera_check.gd
##
## Prints one JSON line `BUILD CAMERA {json}` containing functional checks, `cpu_ms`, `memory_bytes`,
## `steady_memory_delta_bytes`, and `shape_casts_per_frame`.

const CameraBrain := preload("res://addons/aaa_camera/camera_brain.gd")
const FollowRig := preload("res://addons/aaa_camera/follow_rig.gd")
const OrbitRig := preload("res://addons/aaa_camera/orbit_rig.gd")
const WallAvoid := preload("res://addons/aaa_camera/wall_avoid.gd")
const CameraShake := preload("res://addons/aaa_camera/shake.gd")

const MINIMAL_CUSTOM_RIG_SRC := """extends Node3D
var rig_pos: Vector3 = Vector3(3.0, 2.0, -4.0)

func is_rig_available() -> bool:
	return is_inside_tree()

func step_rig(_dt: float) -> void:
	pass

func get_pivot_position() -> Vector3:
	return Vector3(3.0, 1.5, -1.0)

func get_camera_transform() -> Transform3D:
	return Transform3D(Basis.IDENTITY, rig_pos)
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var corridors := await _check_corridors()
	var blends := _check_blends()
	var clocks := await _check_clock_agreement()
	var handover := _check_freed_target_and_rig()
	var shake_rep := _check_shake()
	var robust := await _check_robustness()
	var perf := await _check_performance()
	var report := {
		"corridors": corridors,
		"blends": blends,
		"clocks": clocks,
		"handover": handover,
		"shake": shake_rep,
		"robustness": robust,
		"perf": perf,
		"cpu_ms": perf["cpu_ms"],
		"memory_bytes": perf["memory_bytes"],
		"shape_casts_per_frame": perf["max_casts_per_frame"],
	}
	print("BUILD CAMERA " + JSON.stringify(report))
	await process_frame
	quit(0)


func _check_corridors() -> Dictionary:
	var rng := RandomNumberGenerator.new()
	rng.seed = 20260301
	const BATCHES := 20
	const PER_BATCH := 50
	const STEPS_PER_CORRIDOR := 18
	const DT := 1.0 / 60.0

	var total_corridors := 0
	var total_steps := 0
	var inside_wall_count := 0
	var near_clip_count := 0
	var pulled_in_count := 0
	var non_finite_count := 0
	var max_casts := 0
	var min_clearance := 999.0
	var control_inside_wall := 0

	for batch_idx: int in range(BATCHES):
		var batch_root := Node3D.new()
		batch_root.name = "Batch_%d" % batch_idx
		root.add_child(batch_root)
		var specs: Array[Dictionary] = []
		for local_idx: int in range(PER_BATCH):
			var gx := local_idx % 10
			var gz := floori(float(local_idx) / 10.0)
			var origin := Vector3(float(gx) * 35.0, 0.0, float(gz) * 35.0)
			var spec := _build_corridor(batch_root, origin, rng)
			specs.append(spec)
		await physics_frame
		await physics_frame

		var rig_root := Node3D.new()
		batch_root.add_child(rig_root)
		var target := Node3D.new()
		rig_root.add_child(target)
		var cam := Camera3D.new()
		cam.near = 0.05
		rig_root.add_child(cam)
		var brain := CameraBrain.new()
		brain.manual_step = true
		brain.camera = cam
		brain.wall_probe_radius = 0.22
		brain.wall_skin_width = 0.015
		brain.shake_seed = 77 + batch_idx
		rig_root.add_child(brain)
		var follow := FollowRig.new()
		follow.target = target
		follow.distance = 3.2
		follow.shoulder_offset = Vector3(0.42, 0.12, 0.0)
		follow.pivot_offset = Vector3(0.0, 1.45, 0.0)
		follow.position_damping = 14.0
		follow.rotation_damping = 12.0
		brain.add_child(follow)
		var orbit := OrbitRig.new()
		orbit.target = target
		orbit.distance = 3.4
		orbit.pivot_offset = Vector3(0.0, 1.45, 0.0)
		orbit.position_damping = 14.0
		orbit.look_damping = 18.0
		brain.add_child(orbit)

		for c_idx: int in range(PER_BATCH):
			var spec: Dictionary = specs[c_idx]
			var boxes: Array[AABB] = spec["boxes"]
			var use_orbit: bool = (total_corridors % 2) == 1
			follow.active = not use_orbit
			orbit.active = use_orbit
			if use_orbit:
				orbit.set_angles(rng.randf_range(-PI, PI), deg_to_rad(-10.0), true)
			brain.wall_avoid_enabled = true
			brain.reset()
			_place_target_in_corridor(target, spec, 0.0)
			brain.snap_to_active()
			brain.add_trauma(0.5)
			for s_idx: int in range(STEPS_PER_CORRIDOR):
				var frac := float(s_idx + 1) / float(STEPS_PER_CORRIDOR)
				_place_target_in_corridor(target, spec, frac)
				if use_orbit:
					orbit.add_look_input(0.08, 0.0)
				brain.step(DT)
				total_steps += 1
				if brain.last_frame_shape_casts > max_casts:
					max_casts = brain.last_frame_shape_casts
				if brain.wall_avoid.last_blocked:
					pulled_in_count += 1
				var cam_pos := cam.global_position
				if not cam_pos.is_finite():
					non_finite_count += 1
					continue
				var clearance := _min_distance_to_boxes(cam_pos, boxes)
				if clearance < min_clearance:
					min_clearance = clearance
				if clearance <= 0.0:
					inside_wall_count += 1
				if clearance < 0.05:
					near_clip_count += 1
			# Control check on batch 0 with wall avoidance disabled: proves corridors actually block unobstructed cameras.
			if batch_idx == 0:
				brain.wall_avoid_enabled = false
				brain.reset()
				_place_target_in_corridor(target, spec, 0.0)
				brain.snap_to_active()
				for s_idx: int in range(STEPS_PER_CORRIDOR):
					var frac := float(s_idx + 1) / float(STEPS_PER_CORRIDOR)
					_place_target_in_corridor(target, spec, frac)
					if use_orbit:
						orbit.add_look_input(0.08, 0.0)
					brain.step(DT)
					if _min_distance_to_boxes(cam.global_position, boxes) <= 0.0:
						control_inside_wall += 1
			total_corridors += 1
		batch_root.free()

	# Near-wall overlap check (Fault #3): pivot within 0.10 m (< probe_radius 0.22 m) of a multi-shape StaticBody3D wall.
	var nw_root := Node3D.new()
	root.add_child(nw_root)
	var nw_rng := RandomNumberGenerator.new()
	nw_rng.seed = 40404
	var nw_spec := _build_near_wall_corridor(nw_root, Vector3.ZERO)
	var nw_boxes: Array[AABB] = nw_spec["boxes"]
	await physics_frame
	await physics_frame
	var nw_target := Node3D.new()
	nw_root.add_child(nw_target)
	var nw_cam := Camera3D.new()
	nw_cam.near = 0.05
	nw_root.add_child(nw_cam)
	var nw_brain := CameraBrain.new()
	nw_brain.manual_step = true
	nw_brain.camera = nw_cam
	nw_brain.wall_probe_radius = 0.22
	nw_root.add_child(nw_brain)
	var nw_orbit := OrbitRig.new()
	nw_orbit.priority = 10
	nw_orbit.target = nw_target
	nw_orbit.distance = 3.0
	nw_orbit.pivot_offset = Vector3(0.0, 1.4, 0.0)
	nw_orbit.set_angles(deg_to_rad(-75.0), deg_to_rad(-8.0), true)
	nw_brain.add_child(nw_orbit)
	var nw_follow := FollowRig.new()
	nw_follow.priority = 20
	nw_follow.active = false
	nw_follow.target = nw_target
	nw_follow.distance = 3.0
	nw_follow.shoulder_offset = Vector3(0.45, 0.1, 0.0)
	nw_follow.pivot_offset = Vector3(0.0, 1.4, 0.0)
	nw_follow.blend_duration = 0.3
	nw_brain.add_child(nw_follow)
	# Corridor interior X is [-0.7, +0.7]; place target at x = +0.60 (0.10 m from right wall, overlapping probe sphere!).
	nw_target.global_transform = Transform3D(Basis.IDENTITY, Vector3(0.60, 0.0, -1.0))
	nw_brain.snap_to_active()
	var nw_inside := 0
	var nw_steps := 0
	var nw_max_casts := 0
	for k: int in range(30):
		if k == 15:
			nw_follow.active = true
		nw_target.global_position = Vector3(0.60, 0.0, -1.0 - float(k) * 0.2)
		nw_orbit.add_look_input(0.04, 0.0)
		nw_brain.step(DT)
		nw_steps += 1
		if nw_brain.last_frame_shape_casts > nw_max_casts:
			nw_max_casts = nw_brain.last_frame_shape_casts
		if _min_distance_to_boxes(nw_cam.global_position, nw_boxes) <= 0.0:
			nw_inside += 1
	nw_root.free()

	return {
		"corridors": total_corridors,
		"steps": total_steps,
		"inside_wall_count": inside_wall_count,
		"near_clip_count": near_clip_count,
		"pulled_in_count": pulled_in_count,
		"non_finite_count": non_finite_count,
		"max_shape_casts_per_frame": max_casts,
		"min_clearance_m": snappedf(min_clearance, 0.0001),
		"control_without_avoid_inside_wall": control_inside_wall,
		"near_wall_steps": nw_steps,
		"near_wall_inside_count": nw_inside,
		"near_wall_max_casts": nw_max_casts,
	}


func _build_near_wall_corridor(parent: Node3D, origin: Vector3) -> Dictionary:
	var hw := 0.7
	var h := 2.6
	var t := 0.4
	var boxes: Array[AABB] = [
		_make_box(origin, Vector3(-hw - t, 0.0, -12.0), Vector3(-hw, h, 2.0)),
		_make_box(origin, Vector3(hw, 0.0, -12.0), Vector3(hw + t, h, 2.0)),
		_make_box(origin, Vector3(-hw - t, 0.0, 2.0), Vector3(hw + t, h, 2.0 + t)),
		_make_box(origin, Vector3(-hw - t, h, -12.0), Vector3(hw + t, h + t, 2.0 + t)),
		_make_box(origin, Vector3(-hw - t, -t, -12.0), Vector3(hw + t, 0.0, 2.0 + t)),
	]
	var body := StaticBody3D.new()
	body.collision_layer = 1
	parent.add_child(body)
	for box: AABB in boxes:
		var cs := CollisionShape3D.new()
		var shape := BoxShape3D.new()
		shape.size = box.size
		cs.shape = shape
		cs.position = box.position + box.size * 0.5
		body.add_child(cs)
	return {"boxes": boxes}


func _build_corridor(parent: Node3D, origin: Vector3, rng: RandomNumberGenerator) -> Dictionary:
	var width := rng.randf_range(1.1, 2.5)
	var hw := width * 0.5
	var height := rng.randf_range(2.2, 3.2)
	var leg1 := rng.randf_range(5.0, 9.0)
	var leg2 := rng.randf_range(5.0, 9.0)
	var turn: int = rng.randi_range(-1, 1)  # -1 left, 0 straight + doorway pinch, +1 right
	var t := 0.4
	var boxes: Array[AABB] = []
	if turn == 0:
		var total_len := leg1 + leg2
		boxes.append(_make_box(origin, Vector3(-hw - t, 0.0, -total_len - 1.5), Vector3(-hw, height, 1.5)))
		boxes.append(_make_box(origin, Vector3(hw, 0.0, -total_len - 1.5), Vector3(hw + t, height, 1.5)))
		boxes.append(_make_box(origin, Vector3(-hw - t, 0.0, 1.5), Vector3(hw + t, height, 1.5 + t)))
		boxes.append(_make_box(origin, Vector3(-hw - t, height, -total_len - 1.5), Vector3(hw + t, height + t, 1.5 + t)))
		boxes.append(_make_box(origin, Vector3(-hw - t, -t, -total_len - 1.5), Vector3(hw + t, 0.0, 1.5 + t)))
		var door_hw := rng.randf_range(0.42, minf(0.65, hw - 0.06))
		var z_door := -leg1 * 0.5
		boxes.append(_make_box(origin, Vector3(-hw, 0.0, z_door - 0.175), Vector3(-door_hw, height, z_door + 0.175)))
		boxes.append(_make_box(origin, Vector3(door_hw, 0.0, z_door - 0.175), Vector3(hw, height, z_door + 0.175)))
	else:
		var raw: Array[AABB] = [
			AABB(Vector3(-hw - t, 0.0, -leg1 - hw - t), Vector3(t, height, leg1 + hw + t + 1.5)),
			AABB(Vector3(hw, 0.0, -leg1 + hw), Vector3(t, height, leg1 - hw + 1.5)),
			AABB(Vector3(-hw - t, 0.0, 1.5), Vector3(width + 2.0 * t, height, t)),
			AABB(Vector3(-hw - t, 0.0, -leg1 - hw - t), Vector3(leg2 + 1.5 + hw + t, height, t)),
			AABB(Vector3(hw, 0.0, -leg1 + hw), Vector3(leg2 + 1.5 - hw, height, t)),
			AABB(Vector3(-hw - t, height, -leg1 - hw - t), Vector3(leg2 + 1.5 + hw + t, t, leg1 + hw + t + 1.5 + t)),
			AABB(Vector3(-hw - t, -t, -leg1 - hw - t), Vector3(leg2 + 1.5 + hw + t, t, leg1 + hw + t + 1.5 + t)),
		]
		for local_box: AABB in raw:
			var p0 := local_box.position
			var p1 := local_box.end
			if turn < 0:
				var nx0 := -p1.x
				var nx1 := -p0.x
				p0.x = nx0
				p1.x = nx1
			boxes.append(AABB(origin + p0, p1 - p0))
	var body := StaticBody3D.new()
	body.collision_layer = 1
	parent.add_child(body)
	for box: AABB in boxes:
		var cs := CollisionShape3D.new()
		var shape := BoxShape3D.new()
		shape.size = box.size
		cs.shape = shape
		cs.position = box.position + box.size * 0.5
		body.add_child(cs)
	return {"origin": origin, "leg1": leg1, "leg2": leg2, "turn": turn, "boxes": boxes}


static func _make_box(origin: Vector3, lo: Vector3, hi: Vector3) -> AABB:
	return AABB(origin + lo, hi - lo)


static func _place_target_in_corridor(target: Node3D, spec: Dictionary, frac: float) -> void:
	var origin: Vector3 = spec["origin"]
	var leg1: float = float(spec["leg1"])
	var leg2: float = float(spec["leg2"])
	var turn: int = int(spec["turn"])
	var total := leg1 + leg2
	var dist := clampf(frac, 0.0, 1.0) * total
	var pos := origin
	var yaw := 0.0
	if turn == 0 or dist <= leg1:
		pos = origin + Vector3(0.0, 0.0, -dist)
		yaw = 0.0
	else:
		var along2 := dist - leg1
		pos = origin + Vector3(float(turn) * along2, 0.0, -leg1)
		yaw = -float(turn) * PI * 0.5
	target.global_transform = Transform3D(Basis(Vector3.UP, yaw), pos)


static func _min_distance_to_boxes(p: Vector3, boxes: Array[AABB]) -> float:
	var best := 999.0
	for box: AABB in boxes:
		var lo := box.position
		var hi := box.end
		var dx := maxf(lo.x - p.x, maxf(0.0, p.x - hi.x))
		var dy := maxf(lo.y - p.y, maxf(0.0, p.y - hi.y))
		var dz := maxf(lo.z - p.z, maxf(0.0, p.z - hi.z))
		var d := -1.0 if (dx == 0.0 and dy == 0.0 and dz == 0.0) else sqrt(dx * dx + dy * dy + dz * dz)
		if d < best:
			best = d
	return best


func _check_blends() -> Dictionary:
	const DT := 1.0 / 60.0
	var container := Node3D.new()
	root.add_child(container)
	var target := Node3D.new()
	container.add_child(target)
	var cam := Camera3D.new()
	container.add_child(cam)
	var brain := CameraBrain.new()
	brain.manual_step = true
	# Keep wall avoidance enabled in open space to ensure unobstructed blends and cuts are never damped (Fault #4).
	brain.wall_avoid_enabled = true
	brain.camera = cam
	container.add_child(brain)

	var rig_a := FollowRig.new()
	rig_a.priority = 10
	rig_a.target = target
	rig_a.distance = 3.0
	rig_a.shoulder_offset = Vector3(0.4, 0.1, 0.0)
	rig_a.fov = 65.0
	rig_a.align_to_target_heading = false
	rig_a.fixed_yaw_degrees = 0.0
	brain.add_child(rig_a)

	var rig_b := OrbitRig.new()
	rig_b.priority = 20
	rig_b.active = false
	rig_b.target = target
	rig_b.distance = 5.5
	rig_b.blend_duration = 0.5
	rig_b.fov = 50.0
	rig_b.set_angles(deg_to_rad(55.0), deg_to_rad(-22.0), true)
	brain.add_child(rig_b)

	var rig_c := OrbitRig.new()
	rig_c.priority = 30
	rig_c.active = false
	rig_c.target = target
	rig_c.distance = 2.2
	rig_c.blend_duration = 0.6
	rig_c.fov = 75.0
	rig_c.set_angles(deg_to_rad(-40.0), deg_to_rad(-8.0), true)
	brain.add_child(rig_c)

	# Scenario A: clean moving blend Follow -> Orbit (position + angular speed continuity).
	target.global_position = Vector3.ZERO
	brain.snap_to_active()
	var prev_pos := cam.global_position
	var prev_vel := Vector3.ZERO
	var prev_rot := cam.global_basis.get_rotation_quaternion().normalized()
	var prev_ang_speed := 0.0
	var start_dv := 0.0
	var end_dv := 0.0
	var start_ang_dv := 0.0
	var end_ang_dv := 0.0
	var max_step_a := 0.0
	var max_dv_a := 0.0
	for frame: int in range(1, 95):
		target.global_position = Vector3(float(frame) * DT * 5.0, 0.0, 0.0)
		if frame == 30:
			rig_b.active = true
		brain.step(DT)
		var pos := cam.global_position
		var vel := (pos - prev_pos) / DT
		var step_m := pos.distance_to(prev_pos)
		var dv := vel.distance_to(prev_vel)
		var rot := cam.global_basis.get_rotation_quaternion().normalized()
		var ang_speed := rad_to_deg(prev_rot.angle_to(rot)) / DT
		var ang_dv := absf(ang_speed - prev_ang_speed)
		if frame > 2:
			if step_m > max_step_a:
				max_step_a = step_m
			if dv > max_dv_a:
				max_dv_a = dv
			if frame == 30:
				start_dv = dv
				start_ang_dv = ang_dv
			if frame == 60:
				end_dv = dv
				end_ang_dv = ang_dv
		prev_pos = pos
		prev_vel = vel
		prev_rot = rot
		prev_ang_speed = ang_speed

	# Scenario B: mid-blend interruption (A -> B interrupted at frame 15 of blend by C).
	rig_b.active = false
	rig_c.active = false
	brain.reset()
	target.global_position = Vector3.ZERO
	brain.snap_to_active()
	prev_pos = cam.global_position
	prev_vel = Vector3.ZERO
	prev_rot = cam.global_basis.get_rotation_quaternion().normalized()
	prev_ang_speed = 0.0
	var interrupt_dv := 0.0
	var interrupt_ang_dv := 0.0
	var max_dv_b := 0.0
	for frame: int in range(1, 85):
		target.global_position = Vector3(float(frame) * DT * 5.0, 0.0, 0.0)
		if frame == 20:
			rig_b.active = true
		if frame == 35:
			rig_c.active = true
		brain.step(DT)
		var pos := cam.global_position
		var vel := (pos - prev_pos) / DT
		var dv := vel.distance_to(prev_vel)
		var rot := cam.global_basis.get_rotation_quaternion().normalized()
		var ang_speed := rad_to_deg(prev_rot.angle_to(rot)) / DT
		var ang_dv := absf(ang_speed - prev_ang_speed)
		if frame > 2:
			if dv > max_dv_b:
				max_dv_b = dv
			if frame == 35:
				interrupt_dv = dv
				interrupt_ang_dv = ang_dv
		prev_pos = pos
		prev_vel = vel
		prev_rot = rot
		prev_ang_speed = ang_speed
	var ended_on_c := (brain.get_active_rig() == rig_c) and (not brain.is_blending())
	var final_fov_c := cam.fov

	# Scenario C: 0-second cut (2.0 m -> 5.0 m) in open space with wall_avoid_enabled = true must land immediately.
	rig_a.active = true
	rig_b.active = false
	rig_c.active = false
	rig_a.distance = 2.0
	rig_a.shoulder_offset = Vector3.ZERO
	var rig_cut := OrbitRig.new()
	rig_cut.priority = 40
	rig_cut.active = false
	rig_cut.target = target
	rig_cut.distance = 5.0
	rig_cut.blend_duration = 0.0
	rig_cut.set_angles(0.0, 0.0, true)
	brain.add_child(rig_cut)
	brain.reset()
	target.global_position = Vector3.ZERO
	brain.snap_to_active()
	brain.step(DT)
	rig_cut.active = true
	brain.step(DT)
	var cut_dist := cam.global_position.distance_to(rig_cut.get_pivot_position())
	var cut_dist_err_m := absf(cut_dist - 5.0)

	# Scenario D (Fault #7): stale velocity after empty period must NOT inject velocity on reactivation.
	rig_cut.active = false
	rig_b.active = false
	rig_c.active = false
	rig_a.active = true
	brain.reset()
	target.global_position = Vector3.ZERO
	brain.snap_to_active()
	for frame: int in range(1, 20):
		target.global_position = Vector3(float(frame) * DT * 5.0, 0.0, 0.0)
		brain.step(DT)
	rig_a.active = false
	for _idle_f: int in range(5):
		brain.step(DT)
	var pos_before_reactivate := cam.global_position
	rig_b.active = true
	rig_b.blend_duration = 0.4
	brain.step(DT)
	var reactivate_first_speed_mps := cam.global_position.distance_to(pos_before_reactivate) / DT
	container.free()

	return {
		"clean_start_dv_mps": snappedf(start_dv, 0.0001),
		"clean_end_dv_mps": snappedf(end_dv, 0.0001),
		"clean_start_ang_dv_dps": snappedf(start_ang_dv, 0.01),
		"clean_end_ang_dv_dps": snappedf(end_ang_dv, 0.01),
		"clean_max_step_m": snappedf(max_step_a, 0.0001),
		"clean_max_dv_mps": snappedf(max_dv_a, 0.0001),
		"interrupt_dv_mps": snappedf(interrupt_dv, 0.0001),
		"interrupt_ang_dv_dps": snappedf(interrupt_ang_dv, 0.01),
		"interrupt_max_dv_mps": snappedf(max_dv_b, 0.0001),
		"ended_on_c": ended_on_c,
		"final_fov_c": snappedf(final_fov_c, 0.01),
		"cut_dist_err_m": snappedf(cut_dist_err_m, 0.0001),
		"reactivate_first_speed_mps": snappedf(reactivate_first_speed_mps, 0.0001),
	}


func _check_clock_agreement() -> Dictionary:
	var samples_30 := _run_clock_trajectory(30)
	var samples_144 := _run_clock_trajectory(144)
	var max_pos_cm := 0.0
	var max_ang_deg := 0.0
	var checkpoints := mini(samples_30.size(), samples_144.size())
	for i: int in range(checkpoints):
		var a: Transform3D = samples_30[i]
		var b: Transform3D = samples_144[i]
		var pos_cm := a.origin.distance_to(b.origin) * 100.0
		if pos_cm > max_pos_cm:
			max_pos_cm = pos_cm
		var qa := a.basis.get_rotation_quaternion().normalized()
		var qb := b.basis.get_rotation_quaternion().normalized()
		var dot_val := clampf(absf(qa.dot(qb)), 0.0, 1.0)
		var ang_deg := rad_to_deg(2.0 * acos(dot_val))
		if ang_deg > max_ang_deg:
			max_ang_deg = ang_deg

	# Also verify WallAvoid exponential recovery agreement at 30 fps vs 144 fps with real physics space.
	var room := Node3D.new()
	root.add_child(room)
	var wall := StaticBody3D.new()
	var cs := CollisionShape3D.new()
	var bx := BoxShape3D.new()
	bx.size = Vector3(4.0, 4.0, 0.4)
	cs.shape = bx
	wall.position = Vector3(0.0, 1.5, 1.2)
	wall.add_child(cs)
	room.add_child(wall)
	await physics_frame
	await physics_frame
	var space := root.get_world_3d().direct_space_state
	var wa30 := WallAvoid.new(0.22, 1)
	var wa144 := WallAvoid.new(0.22, 1)
	var pivot := Vector3(0.0, 1.5, 0.0)
	var desired := Vector3(0.0, 1.5, 3.5)
	wa30.resolve(space, pivot, desired, 1.0 / 30.0)
	wa144.resolve(space, pivot, desired, 1.0 / 144.0)
	# Now move pivot past wall so unobstructed distance opens up and recovers smoothly.
	var clear_pivot := Vector3(10.0, 1.5, 0.0)
	var clear_desired := Vector3(10.0, 1.5, 3.5)
	var wall_rec_max_cm := 0.0
	for k: int in range(6):
		var p30 := clear_pivot
		for _s30: int in range(5):
			p30 = wa30.resolve(space, clear_pivot, clear_desired, 1.0 / 30.0)
		var p144 := clear_pivot
		for _s144: int in range(24):
			p144 = wa144.resolve(space, clear_pivot, clear_desired, 1.0 / 144.0)
		var diff_cm := p30.distance_to(p144) * 100.0
		if diff_cm > wall_rec_max_cm:
			wall_rec_max_cm = diff_cm
	room.free()

	return {
		"checkpoints": checkpoints,
		"max_pos_diff_cm": snappedf(max_pos_cm, 0.0001),
		"max_angle_diff_deg": snappedf(max_ang_deg, 0.0001),
		"wall_recovery_max_diff_cm": snappedf(wall_rec_max_cm, 0.0001),
	}


func _run_clock_trajectory(fps: int) -> Array[Transform3D]:
	var dt := 1.0 / float(fps)
	var steps_per_sixth := floori(float(fps) / 6.0)  # 5 for 30 fps, 24 for 144 fps -> exact 1/6 s intervals
	var container := Node3D.new()
	root.add_child(container)
	var target := Node3D.new()
	container.add_child(target)
	var cam := Camera3D.new()
	container.add_child(cam)
	var brain := CameraBrain.new()
	brain.manual_step = true
	brain.wall_avoid_enabled = false
	brain.shake_seed = 12345
	brain.camera = cam
	container.add_child(brain)
	var follow := FollowRig.new()
	follow.priority = 10
	follow.target = target
	follow.distance = 3.2
	follow.shoulder_offset = Vector3(0.4, 0.15, 0.0)
	follow.position_damping = 12.0
	follow.rotation_damping = 10.0
	follow.look_ahead_time = 0.12
	brain.add_child(follow)
	var orbit := OrbitRig.new()
	orbit.priority = 20
	orbit.active = false
	orbit.target = target
	orbit.distance = 4.0
	orbit.blend_duration = 0.5
	orbit.position_damping = 14.0
	orbit.look_damping = 16.0
	orbit.set_angles(0.2, -0.25, true)
	brain.add_child(orbit)

	_eval_clock_target(target, 0.0)
	brain.snap_to_active()
	var out: Array[Transform3D] = []
	var t := 0.0
	for sixth: int in range(1, 25):  # 24 * (1/6 s) = 4.0 s
		if sixth == 10:  # t = 1.5 s
			orbit.active = true
		if sixth == 13:  # t = 2.0 s
			brain.add_trauma(0.65)
		for _step_i: int in range(steps_per_sixth):
			t += dt
			_eval_clock_target(target, t)
			if orbit.active:
				orbit.add_look_input(0.6 * dt, 0.0)
			brain.step(dt)
		out.append(cam.global_transform)
	container.free()
	return out


static func _eval_clock_target(target: Node3D, t: float) -> void:
	var x := 5.0 * t
	var z := 1.2 * sin(0.8 * t)
	var vx := 5.0
	var vz := 1.2 * 0.8 * cos(0.8 * t)
	var yaw := atan2(-vx, -vz)
	target.global_transform = Transform3D(Basis(Vector3.UP, yaw), Vector3(x, 0.0, z))


func _check_freed_target_and_rig() -> Dictionary:
	const DT := 1.0 / 60.0
	var container := Node3D.new()
	root.add_child(container)
	var t_a := Node3D.new()
	t_a.position = Vector3(0.0, 0.0, 0.0)
	var t_b := Node3D.new()
	t_b.position = Vector3(4.0, 0.0, -3.0)
	var t_c := Node3D.new()
	t_c.position = Vector3(-5.0, 0.0, 2.0)
	container.add_child(t_a)
	container.add_child(t_b)
	container.add_child(t_c)
	var cam := Camera3D.new()
	container.add_child(cam)
	var brain := CameraBrain.new()
	brain.manual_step = true
	brain.wall_avoid_enabled = false
	brain.camera = cam
	container.add_child(brain)
	var rig_a := FollowRig.new()
	rig_a.priority = 30
	rig_a.target = t_a
	rig_a.blend_duration = 0.25
	var rig_b := OrbitRig.new()
	rig_b.priority = 20
	rig_b.target = t_b
	rig_b.blend_duration = 0.25
	var rig_c := FollowRig.new()
	rig_c.priority = 10
	rig_c.target = t_c
	rig_c.blend_duration = 0.2
	brain.add_child(rig_a)
	brain.add_child(rig_b)
	brain.add_child(rig_c)

	var events: Array[Dictionary] = []
	brain.active_rig_changed.connect(func(prev_r: Node3D, curr_r: Node3D) -> void:
		events.append({"prev_null": prev_r == null, "curr_name": String(curr_r.name) if curr_r != null else ""})
	)
	rig_a.name = "RigA"
	rig_b.name = "RigB"
	rig_c.name = "RigC"
	brain.snap_to_active()
	for _i: int in range(10):
		t_a.position.x += 4.0 * DT
		brain.step(DT)
	var started_on_a := brain.get_active_rig() == rig_a

	# Free target of active RigA -> must hand over smoothly to RigB.
	var before_free_pos := cam.global_position
	t_a.free()
	brain.step(DT)
	var first_step_after_free_m := cam.global_position.distance_to(before_free_pos)
	var switched_to_b := brain.get_active_rig() == rig_b
	for _i: int in range(30):
		brain.step(DT)
	var settled_on_b_mm := cam.global_position.distance_to(rig_b.get_camera_transform().origin) * 1000.0

	# Free active RigB node itself -> must hand over to RigC with null prev_rig in signal.
	rig_b.free()
	brain.step(DT)
	var switched_to_c := brain.get_active_rig() == rig_c
	var prev_null_after_rig_free := (not events.is_empty()) and bool(events[events.size() - 1]["prev_null"])
	for _i: int in range(25):
		brain.step(DT)

	# Free last remaining target -> brain goes null safely with finite camera and 0 casts.
	t_c.free()
	brain.step(DT)
	var empty_after_last_free := brain.get_active_rig() == null and cam.global_position.is_finite()
	var casts_when_empty := brain.last_frame_shape_casts

	# Fault #1a: non-child rig registered via register_rig() freed mid-blend must coast cleanly (no teleport to origin).
	var far_target_a := Node3D.new()
	far_target_a.position = Vector3(50.0, 0.0, -30.0)
	var far_target_b := Node3D.new()
	far_target_b.position = Vector3(53.0, 0.0, -30.0)
	container.add_child(far_target_a)
	container.add_child(far_target_b)
	var ext_rig_a := FollowRig.new()
	ext_rig_a.priority = 10
	ext_rig_a.target = far_target_a
	ext_rig_a.distance = 3.0
	var ext_rig_b := OrbitRig.new()
	ext_rig_b.priority = 20
	ext_rig_b.active = false
	ext_rig_b.target = far_target_b
	ext_rig_b.distance = 3.5
	ext_rig_b.blend_duration = 0.5
	container.add_child(ext_rig_a)
	container.add_child(ext_rig_b)
	brain.reset()
	brain.register_rig(ext_rig_a)
	brain.register_rig(ext_rig_b)
	brain.snap_to_active()
	for _k: int in range(5):
		brain.step(DT)
	ext_rig_b.active = true
	for _k: int in range(5):
		brain.step(DT)
	var pos_before_ext_free := cam.global_position
	ext_rig_a.free()
	brain.step(DT)
	var mid_blend_free_step_m := cam.global_position.distance_to(pos_before_ext_free)
	container.free()

	return {
		"started_on_a": started_on_a,
		"switched_to_b": switched_to_b,
		"first_step_after_free_m": snappedf(first_step_after_free_m, 0.0001),
		"settled_on_b_mm": snappedf(settled_on_b_mm, 0.001),
		"switched_to_c": switched_to_c,
		"prev_null_after_rig_free": prev_null_after_rig_free,
		"empty_after_last_free": empty_after_last_free,
		"casts_when_empty": casts_when_empty,
		"mid_blend_free_step_m": snappedf(mid_blend_free_step_m, 0.0001),
		"event_count": events.size(),
	}


func _check_shake() -> Dictionary:
	var s1 := CameraShake.new(42)
	var s2 := CameraShake.new(42)
	var s3 := CameraShake.new(99)
	s1.add_trauma(1.0)
	s2.add_trauma(1.0)
	s3.add_trauma(1.0)
	s1.step(0.05)
	s2.step(0.05)
	s3.step(0.05)
	var det_match := s1.position_offset == s2.position_offset and s1.rotation_offset == s2.rotation_offset
	var diff_seed := s1.position_offset != s3.position_offset
	var nonzero_at_one := s1.position_offset.length() > 1e-4 and s1.rotation_offset.length() > 1e-4

	# Turning intensity_scale down to 0 gives exact zero output.
	s1.set_intensity_scale(0.0)
	var zero_immediate := (
		s1.position_offset == Vector3.ZERO
		and s1.rotation_offset == Vector3.ZERO
		and not s1.is_active()
	)
	s1.step(0.05)
	var zero_after_step := s1.position_offset == Vector3.ZERO and s1.rotation_offset == Vector3.ZERO

	# Verify distance falloff formula: (1 - 5/10)^2 = 0.25.
	var sd := CameraShake.new(7)
	sd.add_trauma_at_distance(1.0, 5.0, 10.0)
	var falloff_half := sd.get_trauma()
	sd.add_trauma_at_distance(1.0, 12.0, 10.0)
	var falloff_out := sd.get_trauma()

	# End-to-end brain comparison: trauma=1 with scale=0 must match trauma=0 identically.
	var container := Node3D.new()
	root.add_child(container)
	var target := Node3D.new()
	container.add_child(target)
	var cam_a := Camera3D.new()
	var cam_b := Camera3D.new()
	container.add_child(cam_a)
	container.add_child(cam_b)
	var brain_a := CameraBrain.new()
	brain_a.manual_step = true
	brain_a.wall_avoid_enabled = false
	brain_a.camera = cam_a
	brain_a.shake_intensity_scale = 0.0
	var brain_b := CameraBrain.new()
	brain_b.manual_step = true
	brain_b.wall_avoid_enabled = false
	brain_b.camera = cam_b
	container.add_child(brain_a)
	container.add_child(brain_b)
	var fa := FollowRig.new()
	fa.target = target
	var fb := FollowRig.new()
	fb.target = target
	brain_a.add_child(fa)
	brain_b.add_child(fb)
	brain_a.snap_to_active()
	brain_b.snap_to_active()
	brain_a.add_trauma(1.0)
	for _i: int in range(10):
		brain_a.step(1.0 / 60.0)
		brain_b.step(1.0 / 60.0)
	var brain_zero_diff := cam_a.global_position.distance_to(cam_b.global_position)
	var brain_rot_diff := cam_a.global_basis.get_rotation_quaternion().angle_to(cam_b.global_basis.get_rotation_quaternion())
	container.free()

	return {
		"det_match": det_match,
		"diff_seed": diff_seed,
		"nonzero_at_one": nonzero_at_one,
		"zero_immediate": zero_immediate,
		"zero_after_step": zero_after_step,
		"falloff_half": snappedf(falloff_half, 0.0001),
		"falloff_out": snappedf(falloff_out, 0.0001),
		"brain_zero_pos_diff": brain_zero_diff,
		"brain_zero_rot_diff": brain_rot_diff,
	}


func _check_robustness() -> Dictionary:
	var container := Node3D.new()
	root.add_child(container)

	# 1. Idle brain defaults to UpdateMode.PHYSICS, has zero processing, and zero debug nodes.
	var idle_brain := CameraBrain.new()
	container.add_child(idle_brain)
	var default_physics_mode: bool = idle_brain.update_mode == CameraBrain.UpdateMode.PHYSICS
	var idle_no_proc: bool = (not idle_brain.is_processing()) and (not idle_brain.is_physics_processing())
	var idle_no_debug: bool = not idle_brain.has_debug_view()

	# Fault #9: WallAvoid.new(NAN) keeps both property and SphereShape3D radius synced at 0.22 m.
	var wa_nan_ctor := WallAvoid.new(NAN)
	var nan_ctor_radius_ok: bool = (
		absf(wa_nan_ctor.probe_radius - 0.22) < 1e-5
		and absf(wa_nan_ctor.get_probe_shape_radius() - 0.22) < 1e-5
	)

	# 2. NaN / Inf / empty inputs + pause velocity-spike guard + tree exit/re-enter + debug toggle.
	var target := Node3D.new()
	target.position = Vector3(1.0, 0.0, -2.0)
	container.add_child(target)
	var cam := Camera3D.new()
	container.add_child(cam)
	var brain := CameraBrain.new()
	brain.manual_step = true
	brain.wall_avoid_enabled = false
	brain.camera = cam
	container.add_child(brain)
	var orbit := OrbitRig.new()
	orbit.priority = 10
	orbit.target = target
	brain.add_child(orbit)
	brain.snap_to_active()
	orbit.add_look_input(NAN, INF)
	orbit.set_angles(-INF, NAN, false)
	orbit.add_zoom(NAN)
	brain.add_trauma(NAN)
	brain.add_trauma(INF)
	brain.add_trauma(-5.0)
	brain.set_shake_intensity_scale(NAN)
	brain.step(NAN)
	brain.step(INF)
	brain.step(-0.5)
	brain.step(0.0)
	var wa_nan := brain.wall_avoid.resolve(null, Vector3(NAN, 0.0, 0.0), Vector3(1.0, INF, 0.0), NAN)
	brain.step(1.0 / 60.0)
	var nan_safe: bool = cam.global_transform.is_finite() and is_finite(cam.fov) and wa_nan.is_finite()

	# Pause/unpause with instant target jump during pause must zero `_out_vel` (fails if `_paused_dirty` is removed).
	orbit.position_damping = 0.0
	brain.add_trauma(0.9)
	brain.step(1.0 / 60.0)
	brain.notification(Node.NOTIFICATION_PAUSED)
	target.position += Vector3(10.0, 0.0, 0.0)
	brain.notification(Node.NOTIFICATION_UNPAUSED)
	brain.step(1.0 / 60.0)
	var pos_after_unpause := cam.global_position
	orbit.active = false
	var pause_alt_rig := OrbitRig.new()
	pause_alt_rig.priority = 15
	pause_alt_rig.target = target
	pause_alt_rig.distance = 4.0
	pause_alt_rig.blend_duration = 0.4
	brain.add_child(pause_alt_rig)
	brain.step(1.0 / 60.0)
	var pause_safe: bool = (
		cam.global_transform.is_finite()
		and cam.global_position.distance_to(pos_after_unpause) < 0.25
	)
	brain.remove_child(pause_alt_rig)
	pause_alt_rig.free()
	orbit.active = true
	orbit.position_damping = 14.0

	container.remove_child(brain)
	var clean_after_exit: bool = (not brain.is_blending()) and brain.shake.get_trauma() == 0.0 and brain.get_active_rig() == null
	container.add_child(brain)
	brain.step(1.0 / 60.0)
	var works_after_reenter: bool = brain.get_active_rig() == orbit and cam.global_transform.is_finite()

	# Debug view lifecycle (zero cost off, creates on demand, tears down cleanly).
	brain.debug_draw = true
	brain.step(1.0 / 60.0)
	var debug_created: bool = brain.has_debug_view()
	brain.debug_draw = false
	await process_frame
	var debug_torn_down: bool = not brain.has_debug_view()

	# 3. Re-entrant listener modifying rig list and calling step() inside signal callbacks.
	var rig_extra := FollowRig.new()
	rig_extra.priority = 50
	rig_extra.target = target
	rig_extra.active = false
	brain.add_child(rig_extra)
	var reentrant_log := {"changed": 0, "blend": 0}
	var rig_dynamic := FollowRig.new()
	rig_dynamic.priority = 5
	rig_dynamic.target = target
	container.add_child(rig_dynamic)
	brain.active_rig_changed.connect(func(_p: Node3D, _c: Node3D) -> void:
		reentrant_log["changed"] += 1
		brain.register_rig(rig_dynamic)
		brain.unregister_rig(rig_dynamic)
		brain.step(1.0 / 60.0)
	)
	brain.blend_started.connect(func(_f: Node3D, _t: Node3D, _d: float) -> void:
		reentrant_log["blend"] += 1
		brain.step(1.0 / 60.0)
	)
	rig_extra.active = true
	brain.step(1.0 / 60.0)
	var reentrant_ok: bool = (
		int(reentrant_log["changed"]) == 1
		and int(reentrant_log["blend"]) == 1
		and brain.get_active_rig() == rig_extra
		and cam.global_transform.is_finite()
	)

	# 4. Fault #2: minimal custom rig implementing only the 4 documented methods (no priority property).
	var custom_script := GDScript.new()
	custom_script.source_code = MINIMAL_CUSTOM_RIG_SRC
	custom_script.reload()
	var custom_rig := Node3D.new()
	custom_rig.set_script(custom_script)
	var custom_cam := Camera3D.new()
	var custom_brain := CameraBrain.new()
	custom_brain.manual_step = true
	custom_brain.wall_avoid_enabled = false
	custom_brain.camera = custom_cam
	container.add_child(custom_cam)
	container.add_child(custom_brain)
	custom_brain.add_child(custom_rig)
	custom_brain.snap_to_active()
	custom_brain.step(1.0 / 60.0)
	var custom_rig_ok: bool = (
		custom_brain.get_active_rig() == custom_rig
		and custom_cam.global_position.distance_to(Vector3(3.0, 2.0, -4.0)) < 0.001
	)

	# 5. Faults #1b, #5, #6: automatic _physics_process mode — unregister and freeing last rig clear state & stop ticking.
	var auto_target := Node3D.new()
	var auto_cam := Camera3D.new()
	var auto_brain := CameraBrain.new()
	auto_brain.camera = auto_cam
	container.add_child(auto_target)
	container.add_child(auto_cam)
	container.add_child(auto_brain)
	var auto_events: Array[Dictionary] = []
	auto_brain.active_rig_changed.connect(func(p: Node3D, c: Node3D) -> void:
		auto_events.append({"prev_null": p == null, "curr_null": c == null})
	)
	var auto_rig_1 := FollowRig.new()
	auto_rig_1.priority = 10
	auto_rig_1.target = auto_target
	container.add_child(auto_rig_1)
	auto_brain.register_rig(auto_rig_1)
	await physics_frame
	await physics_frame
	var auto_activated: bool = auto_brain.get_active_rig() == auto_rig_1 and auto_brain.is_physics_processing()
	auto_brain.unregister_rig(auto_rig_1)
	await physics_frame
	await physics_frame
	var auto_unreg_cleared: bool = (
		auto_brain.get_active_rig() == null
		and not auto_brain.is_physics_processing()
		and not auto_brain.is_processing()
	)
	# Now start a blend to a second rig, free the first (so only second remains), then free the last active rig mid-blend!
	var auto_rig_2 := OrbitRig.new()
	auto_rig_2.priority = 20
	auto_rig_2.target = auto_target
	auto_rig_2.blend_duration = 1.0
	container.add_child(auto_rig_2)
	auto_brain.register_rig(auto_rig_1)
	await physics_frame
	auto_brain.register_rig(auto_rig_2)
	await physics_frame
	auto_brain.unregister_rig(auto_rig_1)
	var events_before_last_free := auto_events.size()
	auto_rig_2.free()
	await physics_frame
	await physics_frame
	var auto_last_free_ok: bool = (
		auto_brain.get_active_rig() == null
		and not auto_brain.is_blending()
		and not auto_brain.is_physics_processing()
		and not auto_brain.is_processing()
		and auto_events.size() > events_before_last_free
		and bool(auto_events[auto_events.size() - 1]["prev_null"])
		and bool(auto_events[auto_events.size() - 1]["curr_null"])
	)

	# 6. Two independent CameraBrain instances at once with zero cross-talk.
	var t1 := Node3D.new()
	t1.position = Vector3(-20.0, 0.0, 0.0)
	var t2 := Node3D.new()
	t2.position = Vector3(20.0, 0.0, 0.0)
	container.add_child(t1)
	container.add_child(t2)
	var c1 := Camera3D.new()
	var c2 := Camera3D.new()
	container.add_child(c1)
	container.add_child(c2)
	var b1 := CameraBrain.new()
	b1.manual_step = true
	b1.wall_avoid_enabled = false
	b1.camera = c1
	b1.shake_seed = 10
	var b2 := CameraBrain.new()
	b2.manual_step = true
	b2.wall_avoid_enabled = false
	b2.camera = c2
	b2.shake_seed = 20
	container.add_child(b1)
	container.add_child(b2)
	var r1 := FollowRig.new()
	r1.target = t1
	var r2 := FollowRig.new()
	r2.target = t2
	b1.add_child(r1)
	b2.add_child(r2)
	b1.snap_to_active()
	b2.snap_to_active()
	b1.add_trauma(0.8)
	b1.step(1.0 / 60.0)
	b2.step(1.0 / 60.0)
	var two_instances_ok: bool = (
		c1.global_position.x < -15.0
		and c2.global_position.x > 15.0
		and b1.shake.is_active()
		and not b2.shake.is_active()
	)
	container.free()

	return {
		"default_physics_mode": default_physics_mode,
		"idle_no_proc": idle_no_proc,
		"idle_no_debug": idle_no_debug,
		"nan_ctor_radius_ok": nan_ctor_radius_ok,
		"nan_safe": nan_safe,
		"pause_safe": pause_safe,
		"clean_after_exit": clean_after_exit,
		"works_after_reenter": works_after_reenter,
		"debug_created": debug_created,
		"debug_torn_down": debug_torn_down,
		"reentrant_ok": reentrant_ok,
		"custom_rig_ok": custom_rig_ok,
		"auto_activated": auto_activated,
		"auto_unreg_cleared": auto_unreg_cleared,
		"auto_last_free_ok": auto_last_free_ok,
		"two_instances_ok": two_instances_ok,
	}


func _check_performance() -> Dictionary:
	const DT := 1.0 / 60.0
	const BLOCKS := 100
	const FRAMES_PER_BLOCK := 20

	var container := Node3D.new()
	root.add_child(container)
	var rng := RandomNumberGenerator.new()
	rng.seed = 9001
	_build_corridor(container, Vector3.ZERO, rng)
	await physics_frame
	await physics_frame

	var mem_before := OS.get_static_memory_usage()
	var target := Node3D.new()
	container.add_child(target)
	var cam := Camera3D.new()
	container.add_child(cam)
	var brain := CameraBrain.new()
	brain.manual_step = true
	brain.camera = cam
	brain.wall_avoid_enabled = true
	container.add_child(brain)
	var follow := FollowRig.new()
	follow.priority = 10
	follow.target = target
	brain.add_child(follow)
	var orbit := OrbitRig.new()
	orbit.priority = 5
	orbit.target = target
	brain.add_child(orbit)
	var mem_instance := OS.get_static_memory_usage() - mem_before

	target.position = Vector3(0.0, 0.0, -1.0)
	brain.snap_to_active()
	for _w: int in range(200):
		target.position.z = -1.0 - 0.5 * sin(float(_w) * 0.05)
		brain.step(DT)

	brain.wall_avoid.total_casts = 0
	var max_casts := 0
	var block_ms: Array[float] = []
	block_ms.resize(BLOCKS)
	var steady_mem_before := OS.get_static_memory_usage()
	for blk: int in range(BLOCKS):
		brain.add_trauma(0.4)
		var t0 := Time.get_ticks_usec()
		for f: int in range(FRAMES_PER_BLOCK):
			var phase := float(blk * FRAMES_PER_BLOCK + f) * DT
			target.position = Vector3(0.0, 0.0, -2.0 - 1.5 * sin(phase))
			brain.step(DT)
			if brain.last_frame_shape_casts > max_casts:
				max_casts = brain.last_frame_shape_casts
		var elapsed_ms := float(Time.get_ticks_usec() - t0) / 1000.0 / float(FRAMES_PER_BLOCK)
		block_ms[blk] = elapsed_ms
	var steady_mem_delta := OS.get_static_memory_usage() - steady_mem_before
	var total_casts := brain.wall_avoid.total_casts
	container.free()

	block_ms.sort()
	var sum_ms := 0.0
	for v: float in block_ms:
		sum_ms += v
	var median_ms := block_ms[floori(float(BLOCKS) / 2.0)]
	var p95_ms := block_ms[int(float(BLOCKS) * 0.95)]
	var mean_ms := sum_ms / float(BLOCKS)
	return {
		"frames": BLOCKS * FRAMES_PER_BLOCK,
		"cpu_ms": snappedf(median_ms, 0.0001),
		"cpu_ms_mean": snappedf(mean_ms, 0.0001),
		"cpu_ms_p95": snappedf(p95_ms, 0.0001),
		"memory_bytes": mem_instance,
		"steady_memory_delta_bytes": steady_mem_delta,
		"max_casts_per_frame": max_casts,
		"total_casts": total_casts,
	}
