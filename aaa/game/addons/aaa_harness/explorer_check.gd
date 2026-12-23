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
const STUCK_DEPTH := 1.25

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
	var speed := sprint_speed if Input.is_action_pressed(&"sprint") else walk_speed
	var horiz := Vector3(velocity.x, 0.0, velocity.z)
	var rate := acceleration if is_on_floor() else air_control
	horiz = horiz.move_toward(wish * speed, rate * delta)
	velocity.x = horiz.x
	velocity.z = horiz.z
	if is_on_floor():
		if Input.is_action_just_pressed(&"jump"):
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
		# 5 stuck pockets (1.05 m x 1.05 m, 1.25 m deep drop-in traps: deeper than 0.90 m jump apex)
		{"id": "S1", "kind": "stuck", "x": -10.5, "z": -6.0, "w": 1.05, "d": 1.05},
		{"id": "S2", "kind": "stuck", "x": 10.5, "z": -6.0, "w": 1.05, "d": 1.05},
		{"id": "S3", "kind": "stuck", "x": -10.5, "z": 6.0, "w": 1.05, "d": 1.05},
		{"id": "S4", "kind": "stuck", "x": 10.5, "z": 6.0, "w": 1.05, "d": 1.05},
		{"id": "S5", "kind": "stuck", "x": -6.0, "z": -1.5, "w": 1.05, "d": 1.05},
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

	level.free()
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
	level.free()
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
		level.free()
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
	var fwd := Vector3(-player.global_basis.z.x, 0.0, -player.global_basis.z.z).normalized()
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
	q.from = Vector3(p1.x, pos.y + 0.4, p1.z)
	q.to = Vector3(p1.x, pos.y - 8.0, p1.z)
	var r1 := space.intersect_ray(q)
	if not r1.is_empty():
		return pos.y - (r1["position"] as Vector3).y >= 1.8

	var p2 := pos + fwd * 0.53
	q.from = Vector3(p2.x, pos.y + 0.4, p2.z)
	q.to = Vector3(p2.x, pos.y - 8.0, p2.z)
	if not space.intersect_ray(q).is_empty():
		return false

	# Confirm floor resumes across or on both sides (narrow floor hole).
	var p_far := pos + fwd * 1.05
	q.from = Vector3(p_far.x, pos.y + 0.4, p_far.z)
	q.to = Vector3(p_far.x, pos.y - 1.0, p_far.z)
	if not space.intersect_ray(q).is_empty():
		return true
	q.from = Vector3(p1.x - right.x * 0.45, pos.y + 0.4, p1.z - right.z * 0.45)
	q.to = Vector3(q.from.x, pos.y - 1.0, q.from.z)
	var rl := not space.intersect_ray(q).is_empty()
	q.from = Vector3(p1.x + right.x * 0.45, pos.y + 0.4, p1.z + right.z * 0.45)
	q.to = Vector3(q.from.x, pos.y - 1.0, q.from.z)
	var rr := not space.intersect_ray(q).is_empty()
	return rl and rr


func _release_all_inputs() -> void:
	for action: StringName in [&"move_forward", &"move_back", &"move_left", &"move_right", &"sprint", &"jump"]:
		if Input.is_action_pressed(action):
			Input.action_release(action)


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
