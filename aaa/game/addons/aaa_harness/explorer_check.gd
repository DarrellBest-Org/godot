extends SceneTree
## Headless verification harness for `addons/aaa_harness/explorer.gd` (`tests/test_explore.py`):
##
##     godot --headless --path game --script res://addons/aaa_harness/explorer_check.gd -- <work_dir>
##
## Builds a procedural 9-room 3D test level (25.5 m x 25.5 m) with 20 seeded faults (5 falls out of the world,
## 5 floor holes, 5 stuck pockets, 5 error triggers) and an identical clean copy. Verifies:
## - Idle/unused bot costs zero per-frame processing and allocates no grid buffers.
## - >= 90% of the 20 seeded faults found within 10 minutes (600 s) of game time.
## - 0 false reports on the identical clean copy.
## - Every reported `--spot` reproduces its fault.
## - Deterministic results for the same seed.
## - Bot logic CPU time (`cpu_ms`) and memory (`memory_bytes`) measured and reported.
##
## Prints one JSON line: `BUILD EXPLORER {json}`.

const Explorer := preload("res://addons/aaa_harness/explorer.gd")
const ErrorLog := preload("res://addons/aaa_harness/error_log.gd")

const ARENA_HALF := 12.75
const WALL_LINE := 3.75
const WALL_THICK := 0.24
const WALL_HEIGHT := 3.0
const FLOOR_THICK := 0.5
const PIT_DEPTH := 2.6
const STUCK_DEPTH := 1.30

const PLAYER_SCRIPT_SRC := """extends CharacterBody3D
var walk_speed := 2.4
var sprint_speed := 4.8
var acceleration := 14.0
var air_control := 3.0
var jump_speed := 4.2
var mouse_sensitivity := 0.0022
var _gravity := 9.8
var _pitch := 0.0

func _ready() -> void:
	add_to_group(&"aaa_player")

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion:
		var m := event as InputEventMouseMotion
		look(-m.screen_relative.x * mouse_sensitivity, -m.screen_relative.y * mouse_sensitivity)

func _physics_process(delta: float) -> void:
	var inp := Input.get_vector(&"move_left", &"move_right", &"move_forward", &"move_back")
	var wish := (global_basis * Vector3(inp.x, 0.0, inp.y)).limit_length(1.0)
	var speed := sprint_speed if (InputMap.has_action(&"sprint") and Input.is_action_pressed(&"sprint")) else walk_speed
	var horiz := Vector3(velocity.x, 0.0, velocity.z)
	var rate := acceleration if is_on_floor() else air_control
	horiz = horiz.move_toward(wish * speed, rate * delta)
	velocity.x = horiz.x
	velocity.z = horiz.z
	if is_on_floor():
		if InputMap.has_action(&"jump") and Input.is_action_just_pressed(&"jump"):
			velocity.y = jump_speed
	else:
		velocity.y -= _gravity * delta
	move_and_slide()

func look(yaw: float, pitch: float) -> void:
	rotate_y(yaw)
	_pitch = clampf(_pitch + pitch, -1.5, 1.5)

func place(at: Vector3, yaw_degrees: float) -> void:
	global_position = at
	rotation = Vector3(0.0, deg_to_rad(yaw_degrees), 0.0)
	_pitch = 0.0
	velocity = Vector3.ZERO
"""

var _player_script: GDScript
var _os_log: ErrorLog


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() < 1:
		push_error("usage: explorer_check.gd -- <work_dir>")
		quit(1)
		return
	var work_dir := args[0]
	DirAccess.make_dir_recursive_absolute(work_dir)
	_os_log = ErrorLog.new()
	OS.add_logger(_os_log)
	_ensure_input_actions()
	_player_script = GDScript.new()
	_player_script.source_code = PLAYER_SCRIPT_SRC
	_player_script.reload()

	# 8x wall-clock acceleration at exact 60 Hz physics (`delta = 8.0 / 480.0 = 1/60 s`).
	# `max_physics_steps_per_frame = 1` ensures 1 process frame per physics tick for determinism.
	Engine.physics_ticks_per_second = 480
	Engine.time_scale = 8.0
	Engine.max_physics_steps_per_frame = 1

	var idle := await _check_idle()
	var seeded_out := await _run_seeded_and_repro(work_dir)
	var clean := await _run_clean()
	var det := await _check_determinism()
	var regressions := {
		"missing_actions": await _check_missing_actions(),
		"ramp_elevation": await _check_ramp_elevation(),
		"deep_pit_landing": await _check_deep_pit_landing(),
		"error_overflow": await _check_error_overflow(),
		"player_freed": await _check_player_freed(),
		"exhausted_patrol": await _check_exhausted_patrol(),
		"corner_graze": await _check_corner_graze(),
		"out_of_grid": await _check_out_of_grid_four_sides(),
		"pit_turnaround": await _check_pit_turnaround(),
		"os_engine_errors": _os_log.error_count(),
	}

	await process_frame
	await process_frame
	var report := {
		"cpu_ms": float(seeded_out["seeded"]["cpu_ms"]),
		"memory_bytes": int(seeded_out["seeded"]["memory_bytes"]),
		"idle": idle,
		"seeded": seeded_out["seeded"],
		"reproduction": seeded_out["reproduction"],
		"clean": clean,
		"determinism": det,
		"regressions": regressions,
		"orphans": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)),
	}
	print("BUILD EXPLORER " + JSON.stringify(report))
	await process_frame
	quit(0)


func _ensure_input_actions() -> void:
	var actions: PackedStringArray = ["move_forward", "move_back", "move_left", "move_right", "sprint", "jump"]
	for name in actions:
		var sn := StringName(name)
		if not InputMap.has_action(sn):
			InputMap.add_action(sn, 0.2)


func _check_idle() -> Dictionary:
	var mem_before := OS.get_static_memory_usage()
	var bot := Explorer.new()
	root.add_child(bot)
	for _i in 4:
		await physics_frame
	var proc := bot.is_processing()
	var phys := bot.is_physics_processing()
	var mem_delta := maxi(0, OS.get_static_memory_usage() - mem_before)
	bot.free()
	await process_frame
	return {"is_processing": proc, "is_physics_processing": phys, "memory_bytes": mem_delta}


func _seeded_specs() -> Array[Dictionary]:
	return [
		# 5 falls out of the world (2.0 m x 2.0 m open void cutouts)
		{"id": "F1", "kind": "fall_out_of_world", "x": -9.0, "z": -9.0, "w": 2.0, "d": 2.0},
		{"id": "F2", "kind": "fall_out_of_world", "x": 9.0, "z": -9.0, "w": 2.0, "d": 2.0},
		{"id": "F3", "kind": "fall_out_of_world", "x": -9.0, "z": 9.0, "w": 2.0, "d": 2.0},
		{"id": "F4", "kind": "fall_out_of_world", "x": 9.0, "z": 9.0, "w": 2.0, "d": 2.0},
		{"id": "F5", "kind": "fall_out_of_world", "x": 0.0, "z": -9.0, "w": 2.0, "d": 2.0},
		# 5 floor holes (3 sunken 2.6 m pits + 2 narrow 0.36 m void seams)
		{"id": "H1", "kind": "hole", "sub": "pit", "x": -6.0, "z": -6.0, "w": 1.8, "d": 1.8},
		{"id": "H2", "kind": "hole", "sub": "pit", "x": 6.0, "z": -6.0, "w": 1.8, "d": 1.8},
		{"id": "H3", "kind": "hole", "sub": "pit", "x": 0.0, "z": 9.0, "w": 1.8, "d": 1.8},
		{"id": "H4", "kind": "hole", "sub": "seam", "x": -9.0, "z": 0.0, "w": 0.36, "d": 1.6},
		{"id": "H5", "kind": "hole", "sub": "seam", "x": 9.0, "z": 0.0, "w": 0.36, "d": 1.6},
		# 5 stuck pockets (1.15 m x 1.15 m, 1.30 m deep drop-in traps: deeper than 0.90 m jump apex, max diag 0.78 m < 0.85 m)
		{"id": "S1", "kind": "stuck", "x": -10.5, "z": -6.0, "w": 1.15, "d": 1.15},
		{"id": "S2", "kind": "stuck", "x": 10.5, "z": -6.0, "w": 1.15, "d": 1.15},
		{"id": "S3", "kind": "stuck", "x": -10.5, "z": 6.0, "w": 1.15, "d": 1.15},
		{"id": "S4", "kind": "stuck", "x": 10.5, "z": 6.0, "w": 1.15, "d": 1.15},
		{"id": "S5", "kind": "stuck", "x": -6.0, "z": -1.5, "w": 1.15, "d": 1.15},
		# 5 script/engine error trigger zones
		{"id": "E1", "kind": "error", "x": -6.0, "z": -10.5, "w": 1.6, "d": 1.6},
		{"id": "E2", "kind": "error", "x": 6.0, "z": -10.5, "w": 1.6, "d": 1.6},
		{"id": "E3", "kind": "error", "x": -6.0, "z": 10.5, "w": 1.6, "d": 1.6},
		{"id": "E4", "kind": "error", "x": 6.0, "z": 10.5, "w": 1.6, "d": 1.6},
		{"id": "E5", "kind": "error", "x": 6.0, "z": 1.5, "w": 1.6, "d": 1.6},
	]


func _run_seeded_and_repro(work_dir: String) -> Dictionary:
	var err_log := ErrorLog.new()
	var specs := _seeded_specs()
	var built := _build_level(true, specs, err_log)
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	root.add_child(level)
	for _i in 3:
		await physics_frame

	var map_path := work_dir.path_join("seeded_coverage_raw.png")
	var bot := Explorer.new()
	bot.explore_seed = 42
	bot.max_seconds = 600.0
	bot.cell_size = 1.5
	bot.fall_depth = 6.0
	bot.stop_when_explored = true
	bot.coverage_map_path = map_path
	level.add_child(bot)
	bot.begin(null, player, err_log)
	var result: Dictionary = await bot.finished

	var json_path := work_dir.path_join("seeded_explore.json")
	var f := FileAccess.open(json_path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify(result, "  "))
		f.close()

	var matched: Array[String] = []
	var unmatched := 0
	var reported: Array = result.get("faults", [])
	for rep: Dictionary in reported:
		var rkind := String(rep["kind"])
		var rpos: Array = rep["fault_position"]
		var hit_id := ""
		var best_d := 2.0
		for spec in specs:
			if String(spec["kind"]) != rkind:
				continue
			var d := Vector2(float(rpos[0]) - float(spec["x"]), float(rpos[2]) - float(spec["z"])).length()
			if d < best_d:
				best_d = d
				hit_id = String(spec["id"])
		if hit_id.is_empty():
			unmatched += 1
		elif not matched.has(hit_id):
			matched.append(hit_id)

	var missed: Array[String] = []
	for spec in specs:
		var sid := String(spec["id"])
		if not matched.has(sid):
			missed.append(sid)

	var repro := await _verify_reproduction(player, err_log, reported)

	level.queue_free()
	await process_frame
	await process_frame
	var cov: Dictionary = result.get("coverage", {})
	return {
		"seeded": {
			"seeded_total": specs.size(),
			"matched_count": matched.size(),
			"matched_ids": matched,
			"missed_ids": missed,
			"reported_count": reported.size(),
			"unmatched_reports": unmatched,
			"faults_by_kind": result.get("faults_by_kind", {}),
			"game_seconds": float(result.get("game_seconds", 0.0)),
			"stop_reason": String(result.get("stop_reason", "")),
			"visited_count": int(cov.get("visited_count", 0)),
			"covered_area_m2": float(cov.get("covered_area_m2", 0.0)),
			"cpu_ms": float(result.get("cpu_ms", 0.0)),
			"cpu_ms_stats": result.get("cpu_ms_stats", {}),
			"memory_bytes": int(result.get("memory_bytes", 0)),
			"coverage_map_saved": FileAccess.file_exists(map_path),
			"coverage_map_path": map_path,
			"explore_json_path": json_path,
		},
		"reproduction": repro,
	}


func _run_clean() -> Dictionary:
	var err_log := ErrorLog.new()
	var empty_specs: Array[Dictionary] = []
	var built := _build_level(false, empty_specs, err_log)
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	root.add_child(level)
	for _i in 3:
		await physics_frame

	var bot := Explorer.new()
	bot.explore_seed = 42
	bot.max_seconds = 600.0
	bot.cell_size = 1.5
	bot.fall_depth = 6.0
	bot.stop_when_explored = true
	level.add_child(bot)
	bot.begin(null, player, err_log)
	var result: Dictionary = await bot.finished
	level.queue_free()
	await process_frame
	await process_frame
	var cov: Dictionary = result.get("coverage", {})
	return {
		"ok": bool(result.get("ok", false)),
		"fault_count": int(result.get("fault_count", 0)),
		"faults": result.get("faults", []),
		"game_seconds": float(result.get("game_seconds", 0.0)),
		"stop_reason": String(result.get("stop_reason", "")),
		"visited_count": int(cov.get("visited_count", 0)),
		"covered_area_m2": float(cov.get("covered_area_m2", 0.0)),
		"cpu_ms": float(result.get("cpu_ms", 0.0)),
		"memory_bytes": int(result.get("memory_bytes", 0)),
	}


func _check_determinism() -> Dictionary:
	var specs := _seeded_specs()
	var runs: Array[Dictionary] = []
	for _i in 2:
		var err_log := ErrorLog.new()
		var built := _build_level(true, specs, err_log)
		var level: Node3D = built["root"]
		var player: CharacterBody3D = built["player"]
		root.add_child(level)
		for _f in 3:
			await physics_frame
		var bot := Explorer.new()
		bot.explore_seed = 1337
		bot.max_seconds = 45.0
		bot.cell_size = 1.5
		bot.fall_depth = 6.0
		bot.stop_when_explored = true
		level.add_child(bot)
		bot.begin(null, player, err_log)
		var res: Dictionary = await bot.finished
		runs.append(res)
		level.queue_free()
		await process_frame
		await process_frame
	var fa := JSON.stringify(runs[0].get("faults", []))
	var fb := JSON.stringify(runs[1].get("faults", []))
	var cov_a: Dictionary = runs[0].get("coverage", {})
	var cov_b: Dictionary = runs[1].get("coverage", {})
	return {
		"faults_match": fa == fb,
		"visited_match": int(cov_a.get("visited_count", -1)) == int(cov_b.get("visited_count", -2)),
		"fault_count": (runs[0].get("faults", []) as Array).size(),
		"visited_count": int(cov_a.get("visited_count", 0)),
	}


func _verify_reproduction(player: CharacterBody3D, err_log: ErrorLog, reported: Array) -> Dictionary:
	var reproduced := 0
	var failed: Array[Dictionary] = []
	for rep: Dictionary in reported:
		var kind := String(rep["kind"])
		var spot := String(rep["spot"])
		var ok := await _reproduce_one(player, err_log, kind, spot)
		if ok:
			reproduced += 1
		else:
			failed.append({"id": String(rep.get("id", "")), "kind": kind, "spot": spot})
	return {"total": reported.size(), "reproduced": reproduced, "failed": failed}


func _reproduce_one(player: CharacterBody3D, err_log: ErrorLog, kind: String, spot: String) -> bool:
	_release_all_inputs()
	player.call(&"place", Vector3(0.0, 0.05, 0.0), 0.0)
	for _i in 4:
		await physics_frame
	var parts := spot.split(",")
	if parts.size() < 4:
		return false
	var at := Vector3(parts[0].to_float(), parts[1].to_float(), parts[2].to_float())
	var yaw := parts[3].to_float()
	var err_before := err_log.error_count()
	player.call(&"place", at, yaw)
	await physics_frame

	match kind:
		"fall_out_of_world":
			Input.action_press(&"move_forward")
			var fell := false
			for _t in 160:
				await physics_frame
				if player.global_position.y < -6.0:
					fell = true
					break
			_release_all_inputs()
			return fell
		"hole":
			await physics_frame
			var space := player.get_world_3d().direct_space_state
			if _probe_hole_repro(player, space):
				return true
			# Also verify stepping forward drops into a pit if positioned right at the rim.
			Input.action_press(&"move_forward")
			var dropped := false
			for _t in 60:
				await physics_frame
				if at.y - player.global_position.y >= 1.8:
					dropped = true
					break
			_release_all_inputs()
			return dropped
		"stuck":
			var origin := player.global_position
			var max_dist := 0.0
			var phase_ticks := 39  # 0.65 s at 60 Hz
			for phase in 5:
				_release_all_inputs()
				match phase:
					0:
						Input.action_press(&"move_back")
					1:
						Input.action_press(&"move_back")
						Input.action_press(&"move_left")
						Input.action_press(&"jump")
					2:
						Input.action_press(&"move_back")
						Input.action_press(&"move_right")
						Input.action_press(&"jump")
					3:
						player.call(&"look", deg_to_rad(90.0), 0.0)
						Input.action_press(&"move_forward")
						Input.action_press(&"jump")
					4:
						player.call(&"look", deg_to_rad(90.0), 0.0)
						Input.action_press(&"move_forward")
						Input.action_press(&"jump")
				for t in phase_ticks:
					await physics_frame
					if t == 0:
						Input.action_release(&"jump")
					var d := Vector2(player.global_position.x - origin.x, player.global_position.z - origin.z).length()
					if d > max_dist:
						max_dist = d
			_release_all_inputs()
			return max_dist < 0.85
		"error":
			for _t in 4:
				await physics_frame
				if err_log.error_count() > err_before:
					return true
			Input.action_press(&"move_forward")
			for _t in 10:
				await physics_frame
				if err_log.error_count() > err_before:
					_release_all_inputs()
					return true
			_release_all_inputs()
			return false
	return false


func _probe_hole_repro(player: CharacterBody3D, space: PhysicsDirectSpaceState3D) -> bool:
	var pos := player.global_position
	var fwd := Vector3(-player.global_basis.z.x, 0.0, -player.global_basis.z.z)
	if fwd.length_squared() < 1e-6:
		return false
	fwd = fwd.normalized()
	var right := Vector3(-fwd.z, 0.0, fwd.x)
	var excluded: Array[RID] = [player.get_rid()]
	var q := PhysicsRayQueryParameters3D.new()
	q.collide_with_areas = false
	q.collide_with_bodies = true
	q.exclude = excluded

	q.from = Vector3(pos.x, pos.y + 0.9, pos.z)
	q.to = q.from + fwd * 0.65
	if not space.intersect_ray(q).is_empty():
		return false

	var p1 := pos + fwd * 0.45
	q.from = Vector3(p1.x, pos.y + 0.65, p1.z)
	q.to = Vector3(p1.x, pos.y - 8.0, p1.z)
	var r1 := space.intersect_ray(q)
	if not r1.is_empty():
		return pos.y - (r1["position"] as Vector3).y >= 1.8

	var p2 := pos + fwd * 0.53
	q.from = Vector3(p2.x, pos.y + 0.65, p2.z)
	q.to = Vector3(p2.x, pos.y - 8.0, p2.z)
	if not space.intersect_ray(q).is_empty():
		return false

	# Confirm floor resumes across the full far rim or on both sides (narrow floor hole, not a wide void corner).
	var p_far := pos + fwd * 0.95
	var far_c := _repro_floor_near(space, q, p_far, pos.y)
	var far_l := _repro_floor_near(space, q, p_far - right * 0.45, pos.y)
	var far_r := _repro_floor_near(space, q, p_far + right * 0.45, pos.y)
	if far_c and far_l and far_r:
		return true
	var rl := _repro_floor_near(space, q, p1 - right * 0.45, pos.y)
	var rr := _repro_floor_near(space, q, p1 + right * 0.45, pos.y)
	return rl and rr


static func _repro_floor_near(space: PhysicsDirectSpaceState3D, q: PhysicsRayQueryParameters3D,
		at: Vector3, ref_y: float) -> bool:
	q.from = Vector3(at.x, ref_y + 0.65, at.z)
	q.to = Vector3(at.x, ref_y - 1.0, at.z)
	var hit := space.intersect_ray(q)
	return not hit.is_empty() and absf((hit["position"] as Vector3).y - ref_y) < 0.6


func _release_all_inputs() -> void:
	for action: StringName in [&"move_forward", &"move_back", &"move_left", &"move_right", &"sprint", &"jump"]:
		if InputMap.has_action(action) and Input.is_action_pressed(action):
			Input.action_release(action)


func _make_test_player(spawn: Vector3) -> CharacterBody3D:
	var player := CharacterBody3D.new()
	player.name = "Player"
	player.set_script(_player_script)
	player.collision_layer = 2
	player.collision_mask = 1
	player.floor_max_angle = 0.87
	player.floor_snap_length = 0.3
	var shape_node := CollisionShape3D.new()
	var cap := CapsuleShape3D.new()
	cap.radius = 0.3
	cap.height = 1.8
	shape_node.shape = cap
	shape_node.position = Vector3(0.0, 0.9, 0.0)
	player.add_child(shape_node)
	player.position = spawn
	return player


func _make_walled_box_level(half_w: float, half_d: float, spawn: Vector3) -> Dictionary:
	var level := Node3D.new()
	var body := StaticBody3D.new()
	level.add_child(body)
	_add_box(body, Vector3(0.0, -FLOOR_THICK * 0.5, 0.0), Vector3(half_w * 2.0, FLOOR_THICK, half_d * 2.0))
	var wy := WALL_HEIGHT * 0.5
	var sx := half_w * 2.0 + WALL_THICK * 2.0
	var sz := half_d * 2.0 + WALL_THICK * 2.0
	_add_box(body, Vector3(0.0, wy, -(half_d + WALL_THICK * 0.5)), Vector3(sx, WALL_HEIGHT, WALL_THICK))
	_add_box(body, Vector3(0.0, wy, half_d + WALL_THICK * 0.5), Vector3(sx, WALL_HEIGHT, WALL_THICK))
	_add_box(body, Vector3(-(half_w + WALL_THICK * 0.5), wy, 0.0), Vector3(WALL_THICK, WALL_HEIGHT, sz))
	_add_box(body, Vector3(half_w + WALL_THICK * 0.5, wy, 0.0), Vector3(WALL_THICK, WALL_HEIGHT, sz))
	var player := _make_test_player(spawn)
	level.add_child(player)
	return {"root": level, "body": body, "player": player}


## Regression #1: missing optional actions (`sprint`, `jump`) must never emit InputMap errors or false faults.
func _check_missing_actions() -> Dictionary:
	_release_all_inputs()
	var err_before := _os_log.error_count()
	if InputMap.has_action(&"sprint"):
		InputMap.erase_action(&"sprint")
	if InputMap.has_action(&"jump"):
		InputMap.erase_action(&"jump")
	var built := _make_walled_box_level(3.0, 3.0, Vector3(0.0, 0.05, 0.0))
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	# Add a knee-high obstacle (0.6 m tall, below 1.15 m chest ray) to force STATE_ESCAPE and jump attempt.
	_add_box(built["body"] as StaticBody3D, Vector3(1.5, 0.3, 0.0), Vector3(0.6, 0.6, 0.6))
	root.add_child(level)
	for _i in 3:
		await physics_frame
	var bot := Explorer.new()
	bot.explore_seed = 7
	bot.max_seconds = 8.0
	bot.cell_size = 1.5
	bot.stop_when_explored = false
	level.add_child(bot)
	bot.begin(null, player, _os_log)
	var result: Dictionary = await bot.finished
	level.queue_free()
	await process_frame
	await process_frame
	_ensure_input_actions()
	var cov: Dictionary = result.get("coverage", {})
	return {
		"os_errors_during": _os_log.error_count() - err_before,
		"fault_count": int(result.get("fault_count", 0)),
		"visited_count": int(cov.get("visited_count", 0)),
	}


## Regression #2: walking up a smooth ramp to y=+2.0 m visits upper-floor cells and detects holes up there.
func _check_ramp_elevation() -> Dictionary:
	var level := Node3D.new()
	var body := StaticBody3D.new()
	level.add_child(body)
	# Lower room: x in [-2.25, 1.5], z in [-2.25, 2.25], floor y=0.
	_add_box(body, Vector3(-0.375, -FLOOR_THICK * 0.5, 0.0), Vector3(3.75, FLOOR_THICK, 4.5))
	# Smooth ramp: x in [1.5, 7.5], y from 0.0 to 2.0 (slope 18.435 deg), z in [-2.25, 2.25].
	var ramp_run := 6.0
	var ramp_rise := 2.0
	var ramp_len := sqrt(ramp_run * ramp_run + ramp_rise * ramp_rise)
	var alpha := atan2(ramp_rise, ramp_run)
	var ramp_t := 0.4
	var ramp_cs := CollisionShape3D.new()
	var ramp_box := BoxShape3D.new()
	ramp_box.size = Vector3(ramp_len, ramp_t, 4.5)
	ramp_cs.shape = ramp_box
	ramp_cs.position = Vector3(4.5 - (ramp_t * 0.5) * (-sin(alpha)), 1.0 - (ramp_t * 0.5) * cos(alpha), 0.0)
	ramp_cs.rotation = Vector3(0.0, 0.0, alpha)
	body.add_child(ramp_cs)
	# Upper platform: x in [7.5, 13.5], z in [-2.25, 2.25], y=2.0, with a 1.8 m x 1.8 m pit at (10.5, 0.0) depth 2.6 m.
	var upper_rects: Array[Rect2] = [Rect2(7.5, -2.25, 6.0, 4.5)]
	upper_rects = _subtract_rect(upper_rects, Rect2(10.5 - 0.9, -0.9, 1.8, 1.8))
	for r in upper_rects:
		_add_box(body, Vector3(r.position.x + r.size.x * 0.5, 2.0 - FLOOR_THICK * 0.5, r.position.y + r.size.y * 0.5),
				Vector3(r.size.x, FLOOR_THICK, r.size.y))
	# Pit under (10.5, 0.0): top at y=2.0, bottom at y=-0.6.
	var pt := 0.12
	var pwy := 2.0 - PIT_DEPTH * 0.5
	_add_box(body, Vector3(10.5, 2.0 - PIT_DEPTH - FLOOR_THICK * 0.5, 0.0), Vector3(1.8 + pt * 2.0, FLOOR_THICK, 1.8 + pt * 2.0))
	_add_box(body, Vector3(10.5 - 0.9 - pt * 0.5, pwy, 0.0), Vector3(pt, PIT_DEPTH, 1.8 + pt * 2.0))
	_add_box(body, Vector3(10.5 + 0.9 + pt * 0.5, pwy, 0.0), Vector3(pt, PIT_DEPTH, 1.8 + pt * 2.0))
	_add_box(body, Vector3(10.5, pwy, -0.9 - pt * 0.5), Vector3(1.8, PIT_DEPTH, pt))
	_add_box(body, Vector3(10.5, pwy, 0.9 + pt * 0.5), Vector3(1.8, PIT_DEPTH, pt))
	# Enclosing side and end walls tall enough to cover y=0..5.
	var wall_h := 5.5
	var wy := wall_h * 0.5
	_add_box(body, Vector3(5.625, wy, -(2.25 + WALL_THICK * 0.5)), Vector3(16.25, wall_h, WALL_THICK))
	_add_box(body, Vector3(5.625, wy, 2.25 + WALL_THICK * 0.5), Vector3(16.25, wall_h, WALL_THICK))
	_add_box(body, Vector3(-(2.25 + WALL_THICK * 0.5), wy, 0.0), Vector3(WALL_THICK, wall_h, 5.0))
	_add_box(body, Vector3(13.5 + WALL_THICK * 0.5, wy, 0.0), Vector3(WALL_THICK, wall_h, 5.0))

	var player := _make_test_player(Vector3(0.0, 0.05, 0.0))
	level.add_child(player)
	root.add_child(level)
	for _i in 3:
		await physics_frame

	var err_log := ErrorLog.new()
	var bot := Explorer.new()
	bot.explore_seed = 11
	bot.max_seconds = 120.0
	bot.cell_size = 1.5
	bot.fall_depth = 6.0
	bot.stop_when_explored = true
	level.add_child(bot)
	bot.begin(null, player, err_log)
	var result: Dictionary = await bot.finished
	level.queue_free()
	await process_frame
	await process_frame

	var cov: Dictionary = result.get("coverage", {})
	var upper_visited := 0
	for cell: Array in cov.get("visited_cells", []):
		if int(cell[0]) >= 5:  # x >= 7.5 m (upper platform at y=+2.0 m)
			upper_visited += 1
	var upper_hole := false
	var false_faults := 0
	for f: Dictionary in result.get("faults", []):
		var fp: Array = f["fault_position"]
		if String(f["kind"]) == "hole" and Vector2(float(fp[0]) - 10.5, float(fp[2])).length() < 2.0:
			upper_hole = true
		else:
			false_faults += 1
	return {
		"stop_reason": String(result.get("stop_reason", "")),
		"upper_visited": upper_visited,
		"upper_hole_found": upper_hole,
		"false_faults": false_faults,
		"visited_count": int(cov.get("visited_count", 0)),
	}


## Regression #3: landing on a deep pit floor at y <= -fall_depth (-6.8 m) must still report "hole".
func _check_deep_pit_landing() -> Dictionary:
	var level := Node3D.new()
	var body := StaticBody3D.new()
	level.add_child(body)
	# Upper ledge x in [-1.5, 1.5], y=0.0; deep pit floor x in [1.5, 6.0], y=-6.8 m (below fall_depth=6.0 m).
	_add_box(body, Vector3(0.0, -FLOOR_THICK * 0.5, 0.0), Vector3(3.0, FLOOR_THICK, 3.0))
	_add_box(body, Vector3(3.75, -6.8 - FLOOR_THICK * 0.5, 0.0), Vector3(4.5, FLOOR_THICK, 4.5))
	var player := _make_test_player(Vector3(0.0, 0.05, 0.0))
	# Low gravity keeps impact speed below 3.0 m/s (v = sqrt(2 * 0.4 * 6.8) = 2.33 m/s),
	# and zero air_control keeps the drop vertical onto the -6.8 m floor so airborne fall does not pre-empt landing.
	player.set(&"_gravity", 0.4)
	player.set(&"air_control", 0.0)
	level.add_child(player)
	root.add_child(level)
	for _i in 3:
		await physics_frame
	var bot := Explorer.new()
	bot.explore_seed = 1
	bot.max_seconds = 20.0
	bot.fall_depth = 6.0
	level.add_child(bot)
	var done := {"report": {}}
	bot.finished.connect(func(r: Dictionary) -> void: done["report"] = r)
	bot.begin(null, player, ErrorLog.new())
	# Step off the y=0.0 ledge into the deep pit until landing at y=-6.8 m (max ~7 s game time).
	bot.set_physics_process(true)
	for _i in 3:
		await physics_frame
	# Place right over the centre of the -6.8 m pit floor while keeping the natural y=0.0 -> air transition.
	player.call(&"place", Vector3(3.75, 0.05, 0.0), -90.0)
	var hole_found := false
	for _t in 450:
		await physics_frame
		for f: Dictionary in bot._faults:
			if String(f["kind"]) == "hole":
				hole_found = true
				break
		if hole_found:
			break
	if is_instance_valid(bot) and (done["report"] as Dictionary).is_empty():
		bot._finish("done")
	var faults: Array = (done["report"] as Dictionary).get("faults", [])
	level.queue_free()
	await process_frame
	await process_frame
	return {"hole_found": hole_found, "fault_count": faults.size()}


## Regression #4: after ErrorLog reaches KEEP (200), additional errors must report overflow once, not stale entry 199.
func _check_error_overflow() -> Dictionary:
	var err_log := ErrorLog.new()
	var empty_bt: Array[ScriptBacktrace] = []
	for i in ErrorLog.KEEP:
		err_log._log_error("f", "res://a.gd", i, "ERR", "stale_err_%d" % i, false, Logger.ERROR_TYPE_SCRIPT, empty_bt)
	var built := _make_walled_box_level(3.0, 3.0, Vector3(0.0, 0.05, 0.0))
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	root.add_child(level)
	for _i in 3:
		await physics_frame
	var bot := Explorer.new()
	bot.explore_seed = 1
	bot.max_seconds = 10.0
	level.add_child(bot)
	var done := {"report": {}}
	bot.finished.connect(func(r: Dictionary) -> void: done["report"] = r)
	bot.begin(null, player, err_log)
	for _i in 4:
		await physics_frame
	for j in 3:
		err_log._log_error("f", "res://b.gd", j, "ERR", "overflow_%d" % j, false, Logger.ERROR_TYPE_SCRIPT, empty_bt)
		await physics_frame
	for _i in 3:
		await physics_frame
	bot._finish("done")
	var faults: Array = (done["report"] as Dictionary).get("faults", [])
	level.queue_free()
	await process_frame
	await process_frame
	var stale_seen := false
	var overflow_seen := false
	for f: Dictionary in faults:
		var msg := String(f.get("detail", ""))
		if msg.contains("stale_err_"):
			stale_seen = true
		if msg.contains("overflow"):
			overflow_seen = true
	return {"fault_count": faults.size(), "stale_seen": stale_seen, "overflow_seen": overflow_seen}


## Regression #5: freeing the player mid-run must emit `finished` with stop_reason="player_freed", never hang.
func _check_player_freed() -> Dictionary:
	var built := _make_walled_box_level(3.0, 3.0, Vector3(0.0, 0.05, 0.0))
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	root.add_child(level)
	for _i in 3:
		await physics_frame
	var bot := Explorer.new()
	bot.explore_seed = 1
	bot.max_seconds = 60.0
	level.add_child(bot)
	var done := {"emitted": false, "reason": ""}
	bot.finished.connect(func(r: Dictionary) -> void:
		done["emitted"] = true
		done["ok"] = r.get("ok", true)
		done["detail"] = String(r.get("reason", ""))
		done["reason"] = String(r.get("stop_reason", "")))
	bot.begin(null, player, ErrorLog.new())
	for _i in 6:
		await physics_frame
	player.free()
	for _i in 15:
		if done["emitted"]:
			break
		await physics_frame
	level.queue_free()
	await process_frame
	await process_frame
	return done


## Regression #6: exhausted frontier with stop_when_explored=false (with an unreachable visited cell and in a
## 1-cell isolated box) must stay under the CPU budget instead of scanning all 16,384 cells every tick.
func _check_exhausted_patrol() -> Dictionary:
	var built := _make_walled_box_level(1.5, 1.5, Vector3(0.0, 0.05, 0.0))
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	root.add_child(level)
	for _i in 3:
		await physics_frame
	var bot := Explorer.new()
	bot.explore_seed = 1
	bot.max_seconds = 5.0
	bot.cell_size = 1.5
	bot.stop_when_explored = false
	level.add_child(bot)
	bot.begin(null, player, ErrorLog.new())
	# Inject an unreachable CELL_VISITED cell far outside the 3 m x 3 m room to trigger the old O(grid) spin.
	var far_idx := (bot._half_grid + 20) * bot.grid_size + (bot._half_grid + 20)
	bot._cells[far_idx] = Explorer.CELL_VISITED
	var result: Dictionary = await bot.finished
	level.queue_free()
	await process_frame
	await process_frame

	# Also verify a 1-cell isolated box (no other reachable cells at all) throttles replans cleanly.
	var iso := _make_walled_box_level(0.6, 0.6, Vector3(0.0, 0.05, 0.0))
	var iso_level: Node3D = iso["root"]
	var iso_player: CharacterBody3D = iso["player"]
	root.add_child(iso_level)
	for _i in 3:
		await physics_frame
	var iso_bot := Explorer.new()
	iso_bot.explore_seed = 1
	iso_bot.max_seconds = 3.0
	iso_bot.cell_size = 1.5
	iso_bot.stop_when_explored = false
	iso_level.add_child(iso_bot)
	iso_bot.begin(null, iso_player, ErrorLog.new())
	var iso_res: Dictionary = await iso_bot.finished
	iso_level.queue_free()
	await process_frame
	await process_frame
	return {
		"stop_reason": String(result.get("stop_reason", "")),
		"cpu_ms": float(result.get("cpu_ms", 0.0)),
		"ticks": int(result.get("ticks", 0)),
		"isolated_cpu_ms": float(iso_res.get("cpu_ms", 0.0)),
		"isolated_stop_reason": String(iso_res.get("stop_reason", "")),
	}


## Regression #7: diagonally grazing the corner of a 2.0 m x 2.0 m void cutout must not report a false "hole".
func _check_corner_graze() -> Dictionary:
	var level := Node3D.new()
	var body := StaticBody3D.new()
	level.add_child(body)
	var rects: Array[Rect2] = [Rect2(-12.0, -12.0, 24.0, 24.0)]
	rects = _subtract_rect(rects, Rect2(-10.0, -10.0, 2.0, 2.0))
	for r in rects:
		_add_box(body, Vector3(r.position.x + r.size.x * 0.5, -FLOOR_THICK * 0.5, r.position.y + r.size.y * 0.5),
				Vector3(r.size.x, FLOOR_THICK, r.size.y))
	var player := _make_test_player(Vector3(-7.7, 0.05, -8.5))
	level.add_child(player)
	root.add_child(level)
	for _i in 3:
		await physics_frame
	# Face (-0.707, +0.707) -> yaw +135 deg, grazing corner (-8.0, -8.0) of the 2 m x 2 m cutout.
	player.call(&"place", Vector3(-7.7, 0.0, -8.5), 135.0)
	await physics_frame
	var bot := Explorer.new()
	bot.explore_seed = 1
	bot.max_seconds = 5.0
	level.add_child(bot)
	bot.begin(null, player, ErrorLog.new())
	bot.set_physics_process(false)
	var space := player.get_world_3d().direct_space_state
	bot._probe_hole_ahead(player.global_position, space)
	var hole_reported := false
	for f: Dictionary in bot._faults:
		if String(f["kind"]) == "hole":
			hole_reported = true
	level.queue_free()
	await process_frame
	await process_frame
	return {"false_hole_reported": hole_reported}


## Regression #8: walking/pushed off the visit grid on all four sides (-X, +X, -Z, +Z) must never index past any
## PackedArray, must not wrap x into the next row, and must count those positions as "left_area" in the report.
func _check_out_of_grid_four_sides() -> Dictionary:
	var err_before := _os_log.error_count()
	var built := _make_walled_box_level(8.0, 8.0, Vector3(0.0, 0.05, 0.0))
	var level: Node3D = built["root"]
	var player: CharacterBody3D = built["player"]
	root.add_child(level)
	for _i in 3:
		await physics_frame

	var bot := Explorer.new()
	bot.explore_seed = 5
	bot.max_seconds = 30.0
	bot.cell_size = 1.5
	bot.grid_size = 4  # valid x, z in [-3.75, +2.25) around origin (0, 0)
	bot.stop_when_explored = false
	level.add_child(bot)
	var done := {"report": {}}
	bot.finished.connect(func(r: Dictionary) -> void: done["report"] = r)
	bot.begin(null, player, _os_log)
	await physics_frame

	# Direct bounds checks: x outside must not wrap into the next row; NaN/INF must return -1.
	var row_wrap_blocked := (
		bot._world_to_cell(3.0, 0.0) == -1
		and bot._world_to_cell(-4.5, 0.0) == -1
		and bot._world_to_cell(0.0, 3.0) == -1
		and bot._world_to_cell(0.0, -4.5) == -1
		and bot._world_to_cell(NAN, 0.0) == -1
		and bot._world_to_cell(0.0, INF) == -1
	)

	# Drive the player past each of the four grid boundaries (-X, +X, -Z, +Z) and let the bot tick there.
	var sides: Array[Vector3] = [
		Vector3(-5.0, 0.0, 0.0),
		Vector3(3.75, 0.0, 0.0),
		Vector3(0.0, 0.0, -5.0),
		Vector3(0.0, 0.0, 3.75),
	]
	for spot_pos in sides:
		player.call(&"place", spot_pos, 0.0)
		for _t in 10:
			await physics_frame

	bot._finish("done")
	var rep: Dictionary = done["report"]
	level.queue_free()
	await process_frame
	await process_frame
	var side_counts: Dictionary = rep.get("left_area_sides", {})
	return {
		"os_errors_during": _os_log.error_count() - err_before,
		"row_wrap_blocked": row_wrap_blocked,
		"left_area": int(rep.get("left_area", 0)),
		"neg_x": int(side_counts.get("neg_x", 0)),
		"pos_x": int(side_counts.get("pos_x", 0)),
		"neg_z": int(side_counts.get("neg_z", 0)),
		"pos_z": int(side_counts.get("pos_z", 0)),
	}


## Regression #9: spotting a sunken floor pit must mark ONLY the pit cell as CELL_HAZARD and let the bot turn
## away and explore past it to reach faults on the far side of the room (not paint safe neighbours as hazards).
func _check_pit_turnaround() -> Dictionary:
	var err_log := ErrorLog.new()
	var level := Node3D.new()
	var body := StaticBody3D.new()
	level.add_child(body)
	# 9 m x 4.5 m corridor: x in [-2.25, +6.75], z in [-2.25, +2.25]. Pit dead ahead at (1.5, 0.0),
	# error trigger on the far side at (4.5, 0.0).
	var rects: Array[Rect2] = [Rect2(-2.25, -2.25, 9.0, 4.5)]
	rects = _subtract_rect(rects, Rect2(1.5 - 0.9, -0.9, 1.8, 1.8))
	for r in rects:
		_add_box(body, Vector3(r.position.x + r.size.x * 0.5, -FLOOR_THICK * 0.5, r.position.y + r.size.y * 0.5),
				Vector3(r.size.x, FLOOR_THICK, r.size.y))
	_add_recessed_box(body, 1.5, 0.0, 1.8, 1.8, PIT_DEPTH)
	var wy := WALL_HEIGHT * 0.5
	_add_box(body, Vector3(2.25, wy, -(2.25 + WALL_THICK * 0.5)), Vector3(9.5, WALL_HEIGHT, WALL_THICK))
	_add_box(body, Vector3(2.25, wy, 2.25 + WALL_THICK * 0.5), Vector3(9.5, WALL_HEIGHT, WALL_THICK))
	_add_box(body, Vector3(-(2.25 + WALL_THICK * 0.5), wy, 0.0), Vector3(WALL_THICK, WALL_HEIGHT, 5.0))
	_add_box(body, Vector3(6.75 + WALL_THICK * 0.5, wy, 0.0), Vector3(WALL_THICK, WALL_HEIGHT, 5.0))
	_add_error_trigger(level, "FAR", 4.5, 0.0, 1.6, 1.6, err_log)
	var player := _make_test_player(Vector3(0.0, 0.05, 0.0))
	level.add_child(player)
	root.add_child(level)
	for _i in 3:
		await physics_frame

	var bot := Explorer.new()
	bot.explore_seed = 3
	bot.max_seconds = 60.0
	bot.cell_size = 1.5
	bot.fall_depth = 6.0
	bot.stop_when_explored = true
	level.add_child(bot)
	bot.begin(null, player, err_log)
	var res: Dictionary = await bot.finished
	level.queue_free()
	await process_frame
	await process_frame

	var pit_found := false
	var far_found := false
	for f: Dictionary in res.get("faults", []):
		if String(f["kind"]) == "hole":
			pit_found = true
		elif String(f["kind"]) == "error":
			far_found = true
	var cov: Dictionary = res.get("coverage", {})
	return {
		"pit_found": pit_found,
		"far_error_found": far_found,
		"hazard_count": int(cov.get("hazard_count", 0)),
		"visited_count": int(cov.get("visited_count", 0)),
		"stop_reason": String(res.get("stop_reason", "")),
	}


func _build_level(seeded: bool, specs: Array[Dictionary], err_log: ErrorLog) -> Dictionary:
	var level := Node3D.new()
	level.name = "ExploreLevel"
	var body := StaticBody3D.new()
	body.name = "Geometry"
	level.add_child(body)

	# 1. Floor slabs: exact 2D rectangle subtraction removes only the seeded cutouts.
	var rects: Array[Rect2] = [Rect2(-ARENA_HALF, -ARENA_HALF, ARENA_HALF * 2.0, ARENA_HALF * 2.0)]
	if seeded:
		for spec in specs:
			var kind := String(spec["kind"])
			if kind == "error":
				continue
			var w := float(spec["w"])
			var d := float(spec["d"])
			var cut := Rect2(float(spec["x"]) - w * 0.5, float(spec["z"]) - d * 0.5, w, d)
			rects = _subtract_rect(rects, cut)

	for r in rects:
		_add_box(body, Vector3(r.position.x + r.size.x * 0.5, -FLOOR_THICK * 0.5, r.position.y + r.size.y * 0.5),
				Vector3(r.size.x, FLOOR_THICK, r.size.y))

	# 2. Outer perimeter walls (inner faces at +/- ARENA_HALF).
	var span := ARENA_HALF * 2.0 + WALL_THICK * 2.0
	var wall_y := WALL_HEIGHT * 0.5
	var out_off := ARENA_HALF + WALL_THICK * 0.5
	_add_box(body, Vector3(0.0, wall_y, -out_off), Vector3(span, WALL_HEIGHT, WALL_THICK))
	_add_box(body, Vector3(0.0, wall_y, out_off), Vector3(span, WALL_HEIGHT, WALL_THICK))
	_add_box(body, Vector3(-out_off, wall_y, 0.0), Vector3(WALL_THICK, WALL_HEIGHT, span))
	_add_box(body, Vector3(out_off, wall_y, 0.0), Vector3(WALL_THICK, WALL_HEIGHT, span))

	# 3. Interior dividing walls (3x3 room grid with 3.0 m wide doorways at -7.5, 0.0, +7.5).
	var segs: Array[Vector2] = [
		Vector2(-ARENA_HALF, -9.0),
		Vector2(-6.0, -1.5),
		Vector2(1.5, 6.0),
		Vector2(9.0, ARENA_HALF),
	]
	for line: float in [-WALL_LINE, WALL_LINE]:
		for s in segs:
			var mid := (s.x + s.y) * 0.5
			var length := s.y - s.x
			_add_box(body, Vector3(line, wall_y, mid), Vector3(WALL_THICK, WALL_HEIGHT, length))
			_add_box(body, Vector3(mid, wall_y, line), Vector3(length, WALL_HEIGHT, WALL_THICK))

	# 4. Seeded pits, stuck pockets, and error triggers.
	if seeded:
		for spec in specs:
			var kind := String(spec["kind"])
			var cx := float(spec["x"])
			var cz := float(spec["z"])
			var w := float(spec["w"])
			var d := float(spec["d"])
			if kind == "hole" and String(spec.get("sub", "")) == "pit":
				_add_recessed_box(body, cx, cz, w, d, PIT_DEPTH)
			elif kind == "stuck":
				_add_recessed_box(body, cx, cz, w, d, STUCK_DEPTH)
			elif kind == "error":
				_add_error_trigger(level, String(spec["id"]), cx, cz, w, d, err_log)

	# 5. Test player matching `player.tscn` dimensions and physics.
	var player := CharacterBody3D.new()
	player.name = "Player"
	player.set_script(_player_script)
	player.collision_layer = 2
	player.collision_mask = 1
	player.floor_max_angle = 0.87
	player.floor_snap_length = 0.3
	var shape_node := CollisionShape3D.new()
	var cap := CapsuleShape3D.new()
	cap.radius = 0.3
	cap.height = 1.8
	shape_node.shape = cap
	shape_node.position = Vector3(0.0, 0.9, 0.0)
	player.add_child(shape_node)
	player.position = Vector3(0.0, 0.05, 0.0)
	level.add_child(player)
	return {"root": level, "player": player}


func _add_recessed_box(body: StaticBody3D, cx: float, cz: float, w: float, d: float, depth: float) -> void:
	var t := 0.12
	var x0 := cx - w * 0.5
	var x1 := cx + w * 0.5
	var z0 := cz - d * 0.5
	var z1 := cz + d * 0.5
	var wy := -depth * 0.5
	_add_box(body, Vector3(cx, -depth - FLOOR_THICK * 0.5, cz), Vector3(w + t * 2.0, FLOOR_THICK, d + t * 2.0))
	_add_box(body, Vector3(x0 - t * 0.5, wy, cz), Vector3(t, depth, d + t * 2.0))
	_add_box(body, Vector3(x1 + t * 0.5, wy, cz), Vector3(t, depth, d + t * 2.0))
	_add_box(body, Vector3(cx, wy, z0 - t * 0.5), Vector3(w, depth, t))
	_add_box(body, Vector3(cx, wy, z1 + t * 0.5), Vector3(w, depth, t))


func _add_error_trigger(parent: Node3D, fault_id: String, cx: float, cz: float, w: float, d: float,
		err_log: ErrorLog) -> void:
	var area := Area3D.new()
	area.name = "ErrorTrigger_" + fault_id
	area.collision_layer = 0
	area.collision_mask = 3
	area.position = Vector3(cx, 1.0, cz)
	var cs := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(w, 2.0, d)
	cs.shape = box
	area.add_child(cs)
	var empty_bt: Array[ScriptBacktrace] = []
	area.body_entered.connect(func(entered: Node3D) -> void:
		if entered.is_in_group(&"aaa_player"):
			err_log._log_error("on_body_entered", "res://explore_test_level.gd", 1, "ERR_SCRIPT",
					"seeded trigger error %s" % fault_id, false, Logger.ERROR_TYPE_SCRIPT, empty_bt))
	parent.add_child(area)


static func _add_box(body: StaticBody3D, center: Vector3, size: Vector3) -> void:
	var cs := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	cs.shape = box
	cs.position = center
	body.add_child(cs)


static func _subtract_rect(rects: Array[Rect2], cut: Rect2) -> Array[Rect2]:
	var out: Array[Rect2] = []
	for r in rects:
		if not r.intersects(cut):
			out.append(r)
			continue
		var ox0 := maxf(r.position.x, cut.position.x)
		var ox1 := minf(r.end.x, cut.end.x)
		var oz0 := maxf(r.position.y, cut.position.y)
		var oz1 := minf(r.end.y, cut.end.y)
		if ox0 - r.position.x > 0.001:
			out.append(Rect2(r.position.x, r.position.y, ox0 - r.position.x, r.size.y))
		if r.end.x - ox1 > 0.001:
			out.append(Rect2(ox1, r.position.y, r.end.x - ox1, r.size.y))
		if ox1 - ox0 > 0.001:
			if oz0 - r.position.y > 0.001:
				out.append(Rect2(ox0, r.position.y, ox1 - ox0, oz0 - r.position.y))
			if r.end.y - oz1 > 0.001:
				out.append(Rect2(ox0, oz1, ox1 - ox0, r.end.y - oz1))
	return out
