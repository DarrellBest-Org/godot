extends SceneTree
## 60 Hz 3D physics benchmark (G13) for the AAA platform (`aaa physics-bench`).
##
## Runs headless for CPU timing or rendered (with optional Movie Maker recording) for the speed-colored MultiMesh
## debug view. Free when unused: not an autoload, no idle `_process`, and zero per-step GDScript allocations in
## `StepProbe` and `_step_characters` (`_step_ray_casts` reuses one `PhysicsRayQueryParameters3D`, while Godot's
## `PhysicsDirectSpaceState3D.intersect_ray()` allocates a return Dictionary per hit).
##
## Usage:
##   godot --headless --path game --script res://addons/aaa_harness/physics_bench.gd [-- <request.json>]
##
## Prints one JSON line `BUILD PHYSICS_BENCH {json}` and writes the same report to `request.out` when provided.

const PHYSICS_HZ := 60
const DEFAULT_SEED := 42
const DEFAULT_WARMUP_STEPS := 15
const DEFAULT_STEPS := 60
const DEFAULT_LIMIT_MS := 4.0
const DEFAULT_LIMIT_BODIES := 5000
const RAGDOLL_BODIES := 10
const RAGDOLL_JOINTS := 9
const CHARACTER_SPEED := 4.5
const RAY_OBSTACLE_COUNT := 400
const DEBUG_MAX_RAYS := 256
const ARENA_HALF := 20.0
const CHAR_ARENA_HALF := 25.0
const PILLAR_HALF := 0.8
const CHAR_RADIUS := 0.35
const PILLAR_CLEARANCE := 1.45  # PILLAR_HALF (0.8) + CHAR_RADIUS (0.35) + 0.30 m margin

const DEFAULT_RUNS: Array[Dictionary] = [
	{"scene": "falling_boxes", "count": 5000},
	{"scene": "stacked_wall", "count": 500},
	{"scene": "ragdolls", "count": 50},
	{"scene": "characters", "count": 200},
	{"scene": "ray_casts", "count": 2000},
]

# Ragdoll segment specs: [size_vec3, shape_kind (0=box, 1=sphere, 2=capsule), local_pos, mass_kg].
# Adjacent segments leave 3.5-4.0 cm clearance and disable pair collisions on every joint so no initial overlap occurs.
const RAGDOLL_SEGMENTS: Array = [
	[Vector3(0.36, 0.52, 0.20), 0, Vector3(0.0, 1.15, 0.0), 30.0],
	[Vector3(0.22, 0.22, 0.22), 1, Vector3(0.0, 1.56, 0.0), 5.0],
	[Vector3(0.11, 0.28, 0.11), 2, Vector3(-0.27, 1.25, 0.0), 3.0],
	[Vector3(0.096, 0.26, 0.096), 2, Vector3(-0.27, 0.94, 0.0), 2.0],
	[Vector3(0.11, 0.28, 0.11), 2, Vector3(0.27, 1.25, 0.0), 3.0],
	[Vector3(0.096, 0.26, 0.096), 2, Vector3(0.27, 0.94, 0.0), 2.0],
	[Vector3(0.15, 0.38, 0.15), 2, Vector3(-0.11, 0.66, 0.0), 8.0],
	[Vector3(0.12, 0.38, 0.12), 2, Vector3(-0.11, 0.24, 0.0), 5.0],
	[Vector3(0.15, 0.38, 0.15), 2, Vector3(0.11, 0.66, 0.0), 8.0],
	[Vector3(0.12, 0.38, 0.12), 2, Vector3(0.11, 0.24, 0.0), 5.0],
]

# Ragdoll joints: [body_a_idx, body_b_idx, local_anchor, swing_deg, twist_deg].
const RAGDOLL_JOINT_SPECS: Array = [
	[0, 1, Vector3(0.0, 1.43, 0.0), 40.0, 35.0],
	[0, 2, Vector3(-0.20, 1.35, 0.0), 75.0, 45.0],
	[2, 3, Vector3(-0.27, 1.09, 0.0), 65.0, 20.0],
	[0, 4, Vector3(0.20, 1.35, 0.0), 75.0, 45.0],
	[4, 5, Vector3(0.27, 1.09, 0.0), 65.0, 20.0],
	[0, 6, Vector3(-0.11, 0.87, 0.0), 60.0, 30.0],
	[6, 7, Vector3(-0.11, 0.45, 0.0), 65.0, 15.0],
	[0, 8, Vector3(0.11, 0.87, 0.0), 60.0, 30.0],
	[8, 9, Vector3(0.11, 0.45, 0.0), 65.0, 15.0],
]


## Pre-allocated microsecond probe bracketing `_physics_process` callbacks + `PhysicsServer3D::step()` per 60 Hz step
## with zero per-step heap allocations. Runs at priority -1_000_000 in both `_physics_process` and `_process` (before
## any rendered debug view). Avoids Godot's `Performance.TIME_PHYSICS_PROCESS` monitor, which holds a stale 1-second
## maximum across previous frames/scenes. Note: `PhysicsServer3D::sync()` and `flush_queries()` run immediately before
## `_physics_process` in `main/main.cpp` and are not included in this bracket.
class StepProbe:
	extends Node

	signal phase_finished

	var step_callback: Callable
	var active_phase: int = 0  # 0=idle, 1=warmup, 2=measure
	var warmup_remaining: int = 0
	var target_steps: int = 0
	var measured: int = 0
	var step_ms := PackedFloat64Array()
	var last_step_ms: float = 0.0

	var _step_start_usec: int = 0
	var _steps_this_frame: int = 0

	func _init() -> void:
		process_physics_priority = -1000000
		process_priority = -1000000

	func begin_warmup(steps: int) -> void:
		warmup_remaining = maxi(steps, 0)
		active_phase = 1 if warmup_remaining > 0 else 0
		_steps_this_frame = 0

	func begin_measure(steps: int) -> void:
		target_steps = maxi(steps, 1)
		measured = 0
		step_ms.resize(target_steps)
		_steps_this_frame = 0
		active_phase = 2

	func stop() -> void:
		active_phase = 0
		_steps_this_frame = 0

	func _physics_process(delta: float) -> void:
		if active_phase == 0:
			return
		if _steps_this_frame == 0:
			_step_start_usec = Time.get_ticks_usec()
		_steps_this_frame += 1
		if step_callback.is_valid():
			step_callback.call(delta)

	func _process(_delta: float) -> void:
		if active_phase == 0 or _steps_this_frame <= 0:
			return
		var steps_ran: int = _steps_this_frame
		var per_step_ms: float = (Time.get_ticks_usec() - _step_start_usec) / 1000.0 / float(steps_ran)
		_steps_this_frame = 0
		if active_phase == 1:
			warmup_remaining = maxi(warmup_remaining - steps_ran, 0)
			if warmup_remaining == 0:
				active_phase = 0
		elif active_phase == 2:
			last_step_ms = per_step_ms
			for _s in steps_ran:
				if measured >= target_steps:
					break
				step_ms[measured] = per_step_ms
				measured += 1
			if measured >= target_steps:
				active_phase = 0
		if active_phase == 0:
			# Resume after this callback returns, before another physics step can advance the bodies.
			phase_finished.emit.call_deferred()


## Rendered debug view: one MultiMesh draw call colored by linear speed plus a HUD label. Never built headless.
class DebugView:
	extends Node

	var multimesh: MultiMesh
	var bodies: Array[Node3D] = []
	var body_scales := PackedVector3Array()
	var hud_label: Label
	var scene_label: String = ""
	var physics_label: String = ""
	var probe: StepProbe

	func _process(_delta: float) -> void:
		var active_now: int = 0
		if multimesh != null:
			var n: int = mini(bodies.size(), multimesh.instance_count)
			var has_scales: bool = body_scales.size() == bodies.size()
			for i in n:
				var body: Node3D = bodies[i]
				var xf: Transform3D = body.global_transform
				if has_scales:
					xf.basis = xf.basis.scaled(body_scales[i])
				multimesh.set_instance_transform(i, xf)
				var speed: float = 0.0
				if body is RigidBody3D:
					var rb := body as RigidBody3D
					speed = rb.linear_velocity.length()
					if not rb.sleeping:
						active_now += 1
				elif body is CharacterBody3D:
					speed = (body as CharacterBody3D).velocity.length()
					if speed > 0.01:
						active_now += 1
				var t: float = clampf(speed / 10.0, 0.0, 1.0)
				var col: Color = Color(0.18, 0.42, 0.85).lerp(Color(0.20, 0.82, 0.55), t * 2.0) if t < 0.5 else (
						Color(0.20, 0.82, 0.55).lerp(Color(0.96, 0.42, 0.14), (t - 0.5) * 2.0))
				multimesh.set_instance_color(i, col)
		if hud_label != null and probe != null:
			hud_label.text = "G13 Physics Bench | %s | active: %d | step: %.2f ms | %s" % [
					scene_label, active_now, probe.last_step_ms, physics_label]


var _rendered: bool = DisplayServer.get_name() != "headless"
var _probe: StepProbe
var _arena: Node3D
var _rigid_bodies: Array[RigidBody3D] = []
var _rigid_start_positions := PackedVector3Array()
var _characters: Array[CharacterBody3D] = []
var _char_headings := PackedVector3Array()
var _char_start_positions := PackedVector3Array()
var _ray_from := PackedVector3Array()
var _ray_to := PackedVector3Array()
var _ray_query: PhysicsRayQueryParameters3D
var _last_ray_hits: int = 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var request := _parse_request()
	if request.is_empty():
		quit(1)
		return
	Engine.physics_ticks_per_second = PHYSICS_HZ
	Engine.max_physics_steps_per_frame = 4 if bool(request.get("recording", false)) else 1
	if _rendered:
		DisplayServer.window_set_size(Vector2i(1280, 720))

	_probe = StepProbe.new()
	root.add_child(_probe)
	var seed_val: int = int(request.get("seed", DEFAULT_SEED))
	var warmup_steps: int = int(request.get("warmup_steps", DEFAULT_WARMUP_STEPS))
	var measure_steps: int = int(request.get("steps", DEFAULT_STEPS))
	var limit_ms: float = float(request.get("limit_ms", DEFAULT_LIMIT_MS))
	var limit_bodies: int = int(request.get("limit_bodies", DEFAULT_LIMIT_BODIES))
	var runs: Array = request.get("runs", DEFAULT_RUNS)
	var orphans_before: int = int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))

	var results: Array[Dictionary] = []
	var total_setup_ms: float = 0.0
	for raw_item: Variant in runs:
		var item: Dictionary = raw_item
		var res := await _run_scene(String(item["scene"]), int(item["count"]), seed_val, warmup_steps, measure_steps, limit_ms)
		if res.is_empty():
			_probe.free()
			quit(1)
			return
		total_setup_ms += float(res["setup_ms"])
		results.append(res)

	_probe.free()
	await physics_frame
	await process_frame
	var recording := bool(request.get("recording", false))
	if recording:
		for res in results:
			res["within_limit"] = null
	var limit_check := _evaluate_limit(results, limit_bodies, limit_ms, recording)
	var headline_cpu_ms: float = float(limit_check["measured_ms"]) if bool(limit_check["measured"]) else 0.0
	if not bool(limit_check["measured"]):
		for res in results:
			headline_cpu_ms = maxf(headline_cpu_ms, float(res["cpu_ms"]))
	var worker_threads: int = int(ProjectSettings.get_setting("threading/worker_pool/max_threads", -1))
	if worker_threads <= 0:
		worker_threads = OS.get_processor_count()

	var report := {
		"engine": String(Engine.get_version_info()["string"]),
		"physics_engine": String(ProjectSettings.get_setting("physics/3d/physics_engine", "DEFAULT")),
		"timing_mode": "recording" if recording else "per_step",
		"physics_hz": PHYSICS_HZ, "processor": OS.get_processor_name(), "thread_count": OS.get_processor_count(),
		"worker_threads": worker_threads, "os": "%s %s" % [OS.get_name(), OS.get_version()],
		"renderer": RenderingServer.get_video_adapter_name() if _rendered else "headless",
		"seed": seed_val, "warmup_steps": warmup_steps, "steps": measure_steps,
		"limit_ms": limit_ms, "limit_bodies": limit_bodies,
		"cpu_ms": _round3(headline_cpu_ms), "load_ms": _round3(total_setup_ms),
		"memory_bytes": OS.get_static_memory_usage(), "peak_memory_bytes": OS.get_static_memory_peak_usage(),
		"orphans_after": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)) - orphans_before,
		"results": results, "limit_check": limit_check,
	}
	var out_path: String = String(request.get("out", ""))
	if not out_path.is_empty():
		var out_dir: String = out_path.get_base_dir()
		if not out_dir.is_empty():
			DirAccess.make_dir_recursive_absolute(out_dir)
		var file := FileAccess.open(out_path, FileAccess.WRITE)
		if file == null:
			push_error("physics_bench: cannot write %s" % out_path)
			quit(1)
			return
		file.store_string(JSON.stringify(report, "", true, true))
		file.close()
	print("BUILD PHYSICS_BENCH " + JSON.stringify(report, "", true, true))
	quit(0)


func _parse_request() -> Dictionary:
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		return {
			"runs": DEFAULT_RUNS, "seed": DEFAULT_SEED, "warmup_steps": DEFAULT_WARMUP_STEPS,
			"steps": DEFAULT_STEPS, "limit_ms": DEFAULT_LIMIT_MS, "limit_bodies": DEFAULT_LIMIT_BODIES,
		}
	var text := FileAccess.get_file_as_string(args[0])
	if text.is_empty():
		push_error("physics_bench: cannot read request file %s" % args[0])
		return {}
	var parsed: Variant = JSON.parse_string(text)
	if not (parsed is Dictionary):
		push_error("physics_bench: request file is not a JSON object: %s" % args[0])
		return {}
	return parsed as Dictionary


func _run_scene(scene_name: String, count: int, seed_val: int, warmup_steps: int, measure_steps: int, limit_ms: float) -> Dictionary:
	await physics_frame
	await process_frame
	var mem_before: int = OS.get_static_memory_usage()
	var setup_start: int = Time.get_ticks_usec()
	_arena = Node3D.new()
	_arena.name = "Bench_" + scene_name
	root.add_child(_arena)
	_reset_scene_refs()

	var rng := RandomNumberGenerator.new()
	rng.seed = seed_val
	var meta: Dictionary = {}
	match scene_name:
		"falling_boxes": meta = _build_falling_boxes(count, rng)
		"stacked_wall": meta = _build_stacked_wall(count, rng)
		"ragdolls": meta = _build_ragdolls(count, rng)
		"characters": meta = _build_characters(count, rng)
		"ray_casts": meta = _build_ray_casts(count, rng)
		_:
			push_error("physics_bench: unknown scene '%s'" % scene_name)
			_teardown_arena()
			return {}

	var setup_ms: float = (Time.get_ticks_usec() - setup_start) / 1000.0
	var mem_after_setup: int = OS.get_static_memory_usage()
	_probe.begin_warmup(warmup_steps)
	if _probe.warmup_remaining > 0:
		await _probe.phase_finished

	var awake_before: int = _snapshot_post_warmup(scene_name)
	_probe.begin_measure(measure_steps)
	await _probe.phase_finished
	_probe.stop()

	var mem_delta: int = maxi(maxi(mem_after_setup, OS.get_static_memory_usage()) - mem_before, 0)
	var step_stats := _float_stats(_probe.step_ms)
	var median_ms: float = float(step_stats["median"])
	var post := _inspect_post_measure(scene_name, awake_before)

	# Jolt Physics stubs get_process_info() to return 0; report null when unsupported rather than a misleading 0.
	var server_active: int = PhysicsServer3D.get_process_info(PhysicsServer3D.INFO_ACTIVE_OBJECTS)
	var has_server_info: bool = server_active > 0
	var result := {
		"scene": scene_name, "count": count, "unit": String(meta["unit"]),
		"requested_bodies": int(meta["requested_bodies"]), "active_bodies": int(post["active_bodies"]),
		"active_bodies_min": int(post["active_min"]), "active_bodies_max": int(post["active_max"]),
		"moved_bodies": int(post["moved_bodies"]),
		"engine_active_objects": server_active if has_server_info else null,
		"collision_pairs_final": PhysicsServer3D.get_process_info(PhysicsServer3D.INFO_COLLISION_PAIRS) if has_server_info else null,
		"islands_final": PhysicsServer3D.get_process_info(PhysicsServer3D.INFO_ISLAND_COUNT) if has_server_info else null,
		"joints": int(meta.get("joints", 0)),
		"rays_per_step": count if scene_name == "ray_casts" else 0,
		"ray_hits_per_step": _last_ray_hits if scene_name == "ray_casts" else 0,
		"static_colliders": int(meta.get("static_colliders", 0)),
		"characters_on_floor": int(post["on_floor"]),
		"characters_pillar_overlaps": int(meta.get("pillar_overlaps", 0)),
		"setup_ms": _round3(setup_ms), "step_ms": step_stats, "cpu_ms": _round3(median_ms),
		"memory_bytes": mem_delta, "steps_measured": _probe.measured,
		"setup_digest": String(meta["digest"]), "final_digest": String(post["final_digest"]),
		"final_centroid": post["final_centroid"], "within_limit": _within_limit(step_stats, limit_ms),
	}
	_teardown_arena()
	await physics_frame
	await process_frame
	return result


## Queries PhysicsServer3D.BODY_STATE_SLEEPING (which calls !jolt_body->IsActive() in Jolt and !is_active() in
## GodotPhysics3D) and snapshots starting positions outside the timed window.
func _snapshot_post_warmup(scene_name: String) -> int:
	if scene_name == "characters":
		_char_start_positions.resize(_characters.size())
		for i in _characters.size():
			_char_start_positions[i] = _characters[i].global_position
		return _characters.size()
	if not _rigid_bodies.is_empty():
		_rigid_start_positions.resize(_rigid_bodies.size())
		var awake: int = 0
		for i in _rigid_bodies.size():
			var rid: RID = _rigid_bodies[i].get_rid()
			var xf: Transform3D = PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM)
			_rigid_start_positions[i] = xf.origin
			if not bool(PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_SLEEPING)):
				awake += 1
		return awake
	return 0


func _inspect_post_measure(scene_name: String, awake_before: int) -> Dictionary:
	var h: int = 2166136261
	var centroid := Vector3.ZERO
	if scene_name == "characters":
		var moved: int = 0
		var on_floor: int = 0
		for i in _characters.size():
			var pos: Vector3 = _characters[i].global_position
			centroid += pos
			h = _fnv_vec3(h, pos)
			if pos.distance_to(_char_start_positions[i]) > 0.1:
				moved += 1
			if _characters[i].is_on_floor():
				on_floor += 1
		if not _characters.is_empty():
			centroid /= float(_characters.size())
		return {
			"active_bodies": moved, "active_min": moved, "active_max": moved, "moved_bodies": moved,
			"on_floor": on_floor, "final_digest": "%08x" % h,
			"final_centroid": [_round3(centroid.x), _round3(centroid.y), _round3(centroid.z)],
		}
	if not _rigid_bodies.is_empty():
		var awake: int = 0
		var moved: int = 0
		for i in _rigid_bodies.size():
			var rid: RID = _rigid_bodies[i].get_rid()
			var xf: Transform3D = PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_TRANSFORM)
			var vel: Vector3 = PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY)
			if not bool(PhysicsServer3D.body_get_state(rid, PhysicsServer3D.BODY_STATE_SLEEPING)):
				awake += 1
			if xf.origin.distance_to(_rigid_start_positions[i]) > 1e-4 or vel.length_squared() > 1e-4:
				moved += 1
			centroid += xf.origin
			h = _fnv_vec3(h, xf.origin)
		centroid /= float(_rigid_bodies.size())
		return {
			"active_bodies": awake, "active_min": mini(awake_before, awake), "active_max": maxi(awake_before, awake),
			"moved_bodies": moved, "on_floor": 0, "final_digest": "%08x" % h,
			"final_centroid": [_round3(centroid.x), _round3(centroid.y), _round3(centroid.z)],
		}
	return {
		"active_bodies": 0, "active_min": 0, "active_max": 0, "moved_bodies": 0, "on_floor": 0,
		"final_digest": "%08x" % (_last_ray_hits & 0xFFFFFFFF), "final_centroid": [0.0, 0.0, 0.0],
	}


func _reset_scene_refs() -> void:
	_probe.step_callback = Callable()
	_rigid_bodies.clear()
	_rigid_start_positions.clear()
	_characters.clear()
	_char_headings.clear()
	_char_start_positions.clear()
	_ray_from.clear()
	_ray_to.clear()
	_ray_query = null
	_last_ray_hits = 0


func _teardown_arena() -> void:
	_reset_scene_refs()
	if _arena != null:
		_arena.free()
		_arena = null


# --- scene builders -------------------------------------------------------------------------------------------------


func _add_static_box(pos: Vector3, shape: BoxShape3D) -> void:
	var body := StaticBody3D.new()
	body.position = pos
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	_arena.add_child(body)


func _add_floor_and_walls(half_extent: float, wall_height: float, with_walls: bool) -> int:
	var floor_shape := BoxShape3D.new()
	floor_shape.size = Vector3(half_extent * 4.0, 1.0, half_extent * 4.0)
	_add_static_box(Vector3(0.0, -0.5, 0.0), floor_shape)
	if not with_walls:
		return 1
	var wall_x := BoxShape3D.new()
	wall_x.size = Vector3(1.0, wall_height, half_extent * 2.0 + 1.0)
	var wall_z := BoxShape3D.new()
	wall_z.size = Vector3(half_extent * 2.0 + 1.0, wall_height, 1.0)
	_add_static_box(Vector3(-half_extent - 0.5, wall_height * 0.5, 0.0), wall_x)
	_add_static_box(Vector3(half_extent + 0.5, wall_height * 0.5, 0.0), wall_x)
	_add_static_box(Vector3(0.0, wall_height * 0.5, -half_extent - 0.5), wall_z)
	_add_static_box(Vector3(0.0, wall_height * 0.5, half_extent + 0.5), wall_z)
	return 5


func _build_falling_boxes(count: int, rng: RandomNumberGenerator) -> Dictionary:
	var static_count: int = _add_floor_and_walls(ARENA_HALF, 8.0, true)
	var box_shape := BoxShape3D.new()
	box_shape.size = Vector3(0.5, 0.5, 0.5)
	var cols: int = clampi(int(ceil(sqrt(float(count) / 4.0))), 4, 36)
	var pitch: float = minf(0.95, (ARENA_HALF * 1.75) / float(cols))
	var offset: float = 0.5 * float(cols - 1) * pitch
	var layer_size: int = cols * cols
	var bodies: Array[Node3D] = []
	bodies.resize(count)
	_rigid_bodies.resize(count)
	var h: int = 2166136261

	for i in count:
		var layer: int = i / layer_size
		var rem: int = i % layer_size
		var pos := Vector3(
			float(rem % cols) * pitch - offset + rng.randf_range(-0.12, 0.12),
			1.0 + float(layer) * 0.85 + rng.randf_range(0.0, 0.25),
			float(rem / cols) * pitch - offset + rng.randf_range(-0.12, 0.12),
		)
		var body := RigidBody3D.new()
		body.can_sleep = false
		body.mass = 1.0
		body.position = pos
		body.rotation = Vector3(rng.randf_range(-0.4, 0.4), rng.randf_range(0.0, TAU), rng.randf_range(-0.4, 0.4))
		body.linear_velocity = Vector3(rng.randf_range(-1.5, 1.5), rng.randf_range(-1.0, 0.0), rng.randf_range(-1.5, 1.5))
		var col := CollisionShape3D.new()
		col.shape = box_shape
		body.add_child(col)
		_arena.add_child(body)
		bodies[i] = body
		_rigid_bodies[i] = body
		h = _fnv_vec3(h, pos)

	if _rendered:
		var mesh := BoxMesh.new()
		mesh.size = box_shape.size
		_attach_debug_view("falling_boxes (%d)" % count, Vector3(0.0, 22.0, 34.0), Vector3(0.0, 2.0, 0.0), mesh, bodies, PackedVector3Array())
	return {"unit": "bodies", "requested_bodies": count, "static_colliders": static_count, "digest": "%08x" % h}


func _build_stacked_wall(count: int, rng: RandomNumberGenerator) -> Dictionary:
	var static_count: int = _add_floor_and_walls(30.0, 10.0, false)
	var brick_size := Vector3(0.8, 0.4, 0.4)
	var brick_shape := BoxShape3D.new()
	brick_shape.size = brick_size
	var has_ball: bool = count >= 25
	var brick_count: int = count - 1 if has_ball else count
	var cols: int = mini(25, maxi(5, int(ceil(sqrt(float(mini(brick_count, 500)) * 1.25)))))
	var per_wall: int = cols * 20
	var bricks: Array[Node3D] = []
	bricks.resize(brick_count)
	_rigid_bodies.resize(count)
	var h: int = 2166136261

	for i in brick_count:
		var wall_idx: int = i / per_wall
		var rem: int = i % per_wall
		var row: int = rem / cols
		var col_i: int = rem % cols
		var stagger: float = 0.5 * brick_size.x if (row % 2 == 1) else 0.0
		var pos := Vector3(
			(float(col_i) - 0.5 * float(cols - 1)) * (brick_size.x + 0.01) + stagger,
			0.5 * brick_size.y + float(row) * (brick_size.y + 0.002),
			-float(wall_idx) * 4.5,
		)
		var brick := RigidBody3D.new()
		brick.can_sleep = false
		brick.mass = 2.0
		brick.position = pos
		if not has_ball and row == (brick_count - 1) / cols:
			brick.linear_velocity = Vector3(rng.randf_range(-0.5, 0.5), 0.0, rng.randf_range(-1.5, -0.5))
		var col := CollisionShape3D.new()
		col.shape = brick_shape
		brick.add_child(col)
		_arena.add_child(brick)
		bricks[i] = brick
		_rigid_bodies[i] = brick
		h = _fnv_vec3(h, pos)

	if has_ball:
		var ball := RigidBody3D.new()
		ball.can_sleep = false
		ball.mass = 80.0
		var rows_built: int = mini(20, int(ceil(float(brick_count) / float(cols))))
		var ball_pos := Vector3(rng.randf_range(-0.4, 0.4), maxf(1.5, 0.45 * float(rows_built) * brick_size.y), 5.0)
		ball.position = ball_pos
		ball.linear_velocity = Vector3(rng.randf_range(-0.5, 0.5), 0.0, -18.0)
		var bcol := CollisionShape3D.new()
		var sphere := SphereShape3D.new()
		sphere.radius = 1.2
		bcol.shape = sphere
		ball.add_child(bcol)
		if _rendered:
			var sm := SphereMesh.new()
			sm.radius = 1.2
			sm.height = 2.4
			var mat := StandardMaterial3D.new()
			mat.albedo_color = Color(0.92, 0.28, 0.16)
			sm.material = mat
			var bmesh := MeshInstance3D.new()
			bmesh.mesh = sm
			ball.add_child(bmesh)
		_arena.add_child(ball)
		_rigid_bodies[brick_count] = ball
		h = _fnv_vec3(h, ball_pos)

	if _rendered:
		var mesh := BoxMesh.new()
		mesh.size = brick_size
		_attach_debug_view("stacked_wall (%d)" % count, Vector3(12.0, 9.0, 18.0), Vector3(0.0, 3.0, 0.0), mesh, bricks, PackedVector3Array())
	return {"unit": "bodies", "requested_bodies": count, "static_colliders": static_count, "digest": "%08x" % h}


func _build_ragdolls(count: int, rng: RandomNumberGenerator) -> Dictionary:
	var static_count: int = _add_floor_and_walls(30.0, 6.0, false)
	var step_shape := BoxShape3D.new()
	step_shape.size = Vector3(14.0, 0.6, 1.4)
	for s_idx in 4:
		_add_static_box(Vector3(0.0, 0.3, -6.0 + float(s_idx) * 4.0), step_shape)
		static_count += 1

	var seg_shapes: Array[Shape3D] = []
	for spec: Variant in RAGDOLL_SEGMENTS:
		var entry: Array = spec
		var sz: Vector3 = entry[0]
		var kind: int = int(entry[1])
		if kind == 0:
			var bs := BoxShape3D.new()
			bs.size = sz
			seg_shapes.append(bs)
		elif kind == 1:
			var ss := SphereShape3D.new()
			ss.radius = sz.x * 0.5
			seg_shapes.append(ss)
		else:
			var cs := CapsuleShape3D.new()
			cs.radius = sz.x * 0.5
			cs.height = sz.y
			seg_shapes.append(cs)

	var cols: int = maxi(1, int(ceil(sqrt(float(count)))))
	var offset: float = 0.5 * float(cols - 1) * 2.2
	var all_bodies: Array[Node3D] = []
	all_bodies.resize(count * RAGDOLL_BODIES)
	_rigid_bodies.resize(count * RAGDOLL_BODIES)
	var scales := PackedVector3Array()
	scales.resize(count * RAGDOLL_BODIES)
	var h: int = 2166136261

	for r_idx in count:
		var root_pos := Vector3(
			float(r_idx % cols) * 2.2 - offset + rng.randf_range(-0.2, 0.2),
			2.2 + rng.randf_range(0.0, 3.0),
			float(r_idx / cols) * 2.2 - offset + rng.randf_range(-0.2, 0.2),
		)
		var holder := Node3D.new()
		holder.position = root_pos
		holder.rotation = Vector3(rng.randf_range(-0.35, 0.35), rng.randf_range(0.0, TAU), rng.randf_range(-0.35, 0.35))
		_arena.add_child(holder)
		h = _fnv_vec3(h, root_pos)

		var segs: Array[RigidBody3D] = []
		segs.resize(RAGDOLL_BODIES)
		for s_idx in RAGDOLL_BODIES:
			var entry: Array = RAGDOLL_SEGMENTS[s_idx]
			var seg := RigidBody3D.new()
			seg.name = "S%d" % s_idx
			seg.can_sleep = false
			seg.mass = float(entry[3])
			seg.position = entry[2]
			if s_idx == 0:
				seg.angular_velocity = Vector3(rng.randf_range(-2.0, 2.0), rng.randf_range(-2.0, 2.0), rng.randf_range(-2.0, 2.0))
			var col := CollisionShape3D.new()
			col.shape = seg_shapes[s_idx]
			seg.add_child(col)
			holder.add_child(seg)
			segs[s_idx] = seg
			var flat: int = r_idx * RAGDOLL_BODIES + s_idx
			all_bodies[flat] = seg
			_rigid_bodies[flat] = seg
			scales[flat] = entry[0]

		for j_spec: Variant in RAGDOLL_JOINT_SPECS:
			var je: Array = j_spec
			var joint := ConeTwistJoint3D.new()
			joint.position = je[2]
			joint.exclude_nodes_from_collision = true
			joint.set_param(ConeTwistJoint3D.PARAM_SWING_SPAN, deg_to_rad(float(je[3])))
			joint.set_param(ConeTwistJoint3D.PARAM_TWIST_SPAN, deg_to_rad(float(je[4])))
			holder.add_child(joint)
			joint.node_a = joint.get_path_to(segs[int(je[0])])
			joint.node_b = joint.get_path_to(segs[int(je[1])])

	if _rendered:
		var unit_box := BoxMesh.new()
		unit_box.size = Vector3.ONE
		_attach_debug_view("ragdolls (%d = %d bodies)" % [count, count * RAGDOLL_BODIES], Vector3(0.0, 14.0, 22.0), Vector3(0.0, 1.5, 0.0), unit_box, all_bodies, scales)
	return {"unit": "ragdolls", "requested_bodies": count * RAGDOLL_BODIES, "joints": count * RAGDOLL_JOINTS, "static_colliders": static_count, "digest": "%08x" % h}


func _build_characters(count: int, rng: RandomNumberGenerator) -> Dictionary:
	var cols: int = maxi(1, int(ceil(sqrt(float(count)))))
	var half: float = maxf(CHAR_ARENA_HALF, float(cols) * 0.65)
	var static_count: int = _add_floor_and_walls(half, 4.0, true)
	var pillar_shape := BoxShape3D.new()
	pillar_shape.size = Vector3(PILLAR_HALF * 2.0, 3.0, PILLAR_HALF * 2.0)
	var pillar_positions: Array[Vector3] = []
	for gx in range(-2, 3):
		for gz in range(-2, 3):
			if gx == 0 and gz == 0:
				continue
			var ppos := Vector3(float(gx) * 8.0, 1.5, float(gz) * 8.0)
			_add_static_box(ppos, pillar_shape)
			pillar_positions.append(ppos)
			static_count += 1

	var cap_shape := CapsuleShape3D.new()
	cap_shape.radius = CHAR_RADIUS
	cap_shape.height = 1.8
	var pitch: float = (half * 1.8) / float(cols)
	var offset: float = 0.5 * float(cols - 1) * pitch
	_characters.resize(count)
	_char_headings.resize(count)
	var bodies: Array[Node3D] = []
	bodies.resize(count)
	var h: int = 2166136261
	var pillar_overlaps: int = 0
	var min_clear: float = PILLAR_HALF + CHAR_RADIUS

	for i in count:
		var x: float = float(i % cols) * pitch - offset + rng.randf_range(-0.2, 0.2)
		var z: float = float(i / cols) * pitch - offset + rng.randf_range(-0.2, 0.2)
		# Push spawns outside any nearby pillar (pillars sit on an 8 m grid, so +/-1.45 m stays >=6.5 m from neighbors).
		for ppos in pillar_positions:
			if absf(x - ppos.x) < PILLAR_CLEARANCE and absf(z - ppos.z) < PILLAR_CLEARANCE:
				x = ppos.x - PILLAR_CLEARANCE if x <= ppos.x else ppos.x + PILLAR_CLEARANCE
		x = clampf(x, -half + 1.0, half - 1.0)
		z = clampf(z, -half + 1.0, half - 1.0)
		for ppos in pillar_positions:
			if absf(x - ppos.x) < min_clear and absf(z - ppos.z) < min_clear:
				pillar_overlaps += 1
		var pos := Vector3(x, 0.91, z)
		var angle: float = rng.randf_range(0.0, TAU)
		var ch := CharacterBody3D.new()
		ch.position = pos
		var col := CollisionShape3D.new()
		col.shape = cap_shape
		ch.add_child(col)
		_arena.add_child(ch)
		_characters[i] = ch
		_char_headings[i] = Vector3(cos(angle), 0.0, sin(angle))
		bodies[i] = ch
		h = _fnv_vec3(h, pos)

	_probe.step_callback = _step_characters
	if _rendered:
		var cap_mesh := CapsuleMesh.new()
		cap_mesh.radius = cap_shape.radius
		cap_mesh.height = cap_shape.height
		_attach_debug_view("characters (%d)" % count, Vector3(0.0, 26.0, 36.0), Vector3(0.0, 1.0, 0.0), cap_mesh, bodies, PackedVector3Array())
		_add_static_boxes_visual(pillar_shape.size, pillar_positions, Color(0.42, 0.45, 0.50))
	return {
		"unit": "characters", "requested_bodies": count, "static_colliders": static_count,
		"pillar_overlaps": pillar_overlaps, "digest": "%08x" % h,
	}


func _step_characters(delta: float) -> void:
	for i in _characters.size():
		var ch: CharacterBody3D = _characters[i]
		var heading: Vector3 = _char_headings[i]
		var vy: float = 0.0 if ch.is_on_floor() else ch.velocity.y - 9.8 * delta
		ch.velocity = Vector3(heading.x * CHARACTER_SPEED, vy, heading.z * CHARACTER_SPEED)
		ch.move_and_slide()
		if ch.is_on_wall():
			var normal: Vector3 = ch.get_wall_normal()
			normal.y = 0.0
			if normal.length_squared() > 1e-4:
				normal = normal.normalized()
				var reflected: Vector3 = heading - normal * (2.0 * heading.dot(normal))
				if reflected.length_squared() > 1e-4:
					_char_headings[i] = reflected.normalized()


func _build_ray_casts(count: int, rng: RandomNumberGenerator) -> Dictionary:
	var static_count: int = _add_floor_and_walls(35.0, 4.0, false)
	var obs_shape := BoxShape3D.new()
	obs_shape.size = Vector3(1.6, 1.6, 1.6)
	var obs_positions: Array[Vector3] = []
	obs_positions.resize(RAY_OBSTACLE_COUNT)
	var h: int = 2166136261

	for i in RAY_OBSTACLE_COUNT:
		var pos := Vector3(rng.randf_range(-28.0, 28.0), rng.randf_range(0.8, 10.0), rng.randf_range(-28.0, 28.0))
		_add_static_box(pos, obs_shape)
		obs_positions[i] = pos
		static_count += 1
		h = _fnv_vec3(h, pos)

	_ray_from.resize(count)
	_ray_to.resize(count)
	for i in count:
		var origin := Vector3(rng.randf_range(-26.0, 26.0), rng.randf_range(3.0, 14.0), rng.randf_range(-26.0, 26.0))
		var dir := Vector3(rng.randf_range(-0.9, 0.9), rng.randf_range(-0.65, -0.05), rng.randf_range(-0.9, 0.9)).normalized()
		_ray_from[i] = origin
		_ray_to[i] = origin + dir * rng.randf_range(35.0, 60.0)
		h = _fnv_vec3(h, origin)

	_ray_query = PhysicsRayQueryParameters3D.create(Vector3.ZERO, Vector3.DOWN)
	_probe.step_callback = _step_ray_casts
	if _rendered:
		_attach_debug_view("ray_casts (%d/step)" % count, Vector3(0.0, 26.0, 42.0), Vector3(0.0, 4.0, 0.0), null, [] as Array[Node3D], PackedVector3Array())
		_add_static_boxes_visual(obs_shape.size, obs_positions, Color(0.45, 0.50, 0.58))
		_add_ray_lines_visual(mini(count, DEBUG_MAX_RAYS))
	return {"unit": "rays", "requested_bodies": 0, "static_colliders": static_count, "digest": "%08x" % h}


func _step_ray_casts(_delta: float) -> void:
	var space: PhysicsDirectSpaceState3D = _arena.get_world_3d().direct_space_state
	var hits: int = 0
	for i in _ray_from.size():
		_ray_query.from = _ray_from[i]
		_ray_query.to = _ray_to[i]
		if not space.intersect_ray(_ray_query).is_empty():
			hits += 1
	_last_ray_hits = hits


# --- debug view helpers (rendered mode only) ------------------------------------------------------------------------


func _attach_debug_view(title: String, eye: Vector3, target: Vector3, mesh: Mesh, bodies: Array[Node3D], scales: PackedVector3Array) -> void:
	var env_node := WorldEnvironment.new()
	var env := Environment.new()
	var sky := Sky.new()
	sky.sky_material = ProceduralSkyMaterial.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env_node.environment = env
	_arena.add_child(env_node)

	var sun := DirectionalLight3D.new()
	sun.look_at_from_position(Vector3(18.0, 28.0, 20.0), Vector3.ZERO, Vector3.UP)
	sun.light_energy = 1.4
	_arena.add_child(sun)

	var cam := Camera3D.new()
	cam.fov = 55.0
	cam.far = 300.0
	cam.look_at_from_position(eye, target, Vector3.UP)
	_arena.add_child(cam)
	cam.make_current()

	var plane := PlaneMesh.new()
	plane.size = Vector2(140.0, 140.0)
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.20, 0.22, 0.25)
	floor_mat.roughness = 0.85
	plane.material = floor_mat
	var floor_mesh := MeshInstance3D.new()
	floor_mesh.mesh = plane
	_arena.add_child(floor_mesh)

	var view := DebugView.new()
	view.scene_label = title
	view.physics_label = String(ProjectSettings.get_setting("physics/3d/physics_engine", "DEFAULT"))
	view.probe = _probe
	view.bodies = bodies
	view.body_scales = scales
	if mesh != null and not bodies.is_empty():
		var mat := StandardMaterial3D.new()
		mat.vertex_color_use_as_albedo = true
		mat.roughness = 0.55
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.mesh = mesh
		mm.instance_count = bodies.size()
		var mmi := MultiMeshInstance3D.new()
		mmi.multimesh = mm
		mmi.material_override = mat
		mmi.custom_aabb = AABB(Vector3(-80.0, -5.0, -80.0), Vector3(160.0, 60.0, 160.0))
		_arena.add_child(mmi)
		view.multimesh = mm

	var hud := CanvasLayer.new()
	var label := Label.new()
	label.position = Vector2(16.0, 12.0)
	label.text = "G13 Physics Bench | %s" % title
	hud.add_child(label)
	_arena.add_child(hud)
	view.hud_label = label
	_arena.add_child(view)


func _add_static_boxes_visual(size: Vector3, positions: Array[Vector3], color: Color) -> void:
	if positions.is_empty():
		return
	var mesh := BoxMesh.new()
	mesh.size = size
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = 0.75
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = mesh
	mm.instance_count = positions.size()
	for i in positions.size():
		mm.set_instance_transform(i, Transform3D(Basis.IDENTITY, positions[i]))
	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	mmi.material_override = mat
	_arena.add_child(mmi)


func _add_ray_lines_visual(sample_count: int) -> void:
	if sample_count <= 0:
		return
	var verts := PackedVector3Array()
	var colors := PackedColorArray()
	verts.resize(sample_count * 2)
	colors.resize(sample_count * 2)
	for i in sample_count:
		verts[i * 2] = _ray_from[i]
		verts[i * 2 + 1] = _ray_to[i]
		colors[i * 2] = Color(0.15, 0.90, 0.55)
		colors[i * 2 + 1] = Color(0.95, 0.55, 0.15)
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_COLOR] = colors
	var line_mesh := ArrayMesh.new()
	line_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	var mi := MeshInstance3D.new()
	mi.mesh = line_mesh
	mi.material_override = mat
	_arena.add_child(mi)


# --- statistics and hashing -----------------------------------------------------------------------------------------


static func _fnv_vec3(seed_hash: int, v: Vector3) -> int:
	var h: int = ((seed_hash ^ (int(round(v.x * 1000.0)) & 0xFFFFFFFF)) * 16777619) & 0xFFFFFFFF
	h = ((h ^ (int(round(v.y * 1000.0)) & 0xFFFFFFFF)) * 16777619) & 0xFFFFFFFF
	return ((h ^ (int(round(v.z * 1000.0)) & 0xFFFFFFFF)) * 16777619) & 0xFFFFFFFF


static func _float_stats(values: PackedFloat64Array) -> Dictionary:
	if values.is_empty():
		return {"mean": 0.0, "median": 0.0, "p95": 0.0, "p99": 0.0, "min": 0.0, "max": 0.0}
	var sorted := values.duplicate()
	sorted.sort()
	var total: float = 0.0
	for v in sorted:
		total += v
	return {
		"mean": _round3(total / float(sorted.size())), "median": _percentile(sorted, 0.5),
		"p95": _percentile(sorted, 0.95), "p99": _round3(_percentile(sorted, 0.99)),
		"min": _round3(sorted[0]), "max": _round3(sorted[sorted.size() - 1]),
	}


static func _percentile(sorted: PackedFloat64Array, q: float) -> float:
	var pos: float = q * float(sorted.size() - 1)
	var low: int = int(floor(pos))
	return lerpf(sorted[low], sorted[mini(low + 1, sorted.size() - 1)], pos - float(low))


static func _round3(value: float) -> float:
	return snappedf(value, 0.001)


static func _within_limit(stats: Dictionary, limit_ms: float) -> bool:
	var median_ms := float(stats["median"])
	var p95_ms := float(stats["p95"])
	return median_ms >= 0.0 and median_ms <= p95_ms and p95_ms <= limit_ms


static func _evaluate_limit(results: Array[Dictionary], target_bodies: int, limit_ms: float, recording: bool) -> Dictionary:
	var chosen: Dictionary = {}
	for res in results:
		if String(res["scene"]) == "falling_boxes" and int(res["requested_bodies"]) >= target_bodies:
			if chosen.is_empty() or int(res["requested_bodies"]) < int(chosen["requested_bodies"]):
				chosen = res
	if recording or chosen.is_empty():
		return {
			"measured": false, "scene": "falling_boxes", "target_bodies": target_bodies, "active_bodies": null,
			"limit_ms": limit_ms, "hz": PHYSICS_HZ, "measured_ms": null, "p95_ms": null, "passed": null,
		}
	var step_stats: Dictionary = chosen["step_ms"]
	var median_ms: float = float(step_stats["median"])
	var active_bodies: int = int(chosen["active_bodies"])
	var requested := int(chosen["requested_bodies"])
	var valid_load := active_bodies == requested and int(chosen["active_bodies_min"]) == requested \
			and int(chosen["moved_bodies"]) > 0 and int(chosen["count"]) == requested
	return {
		"measured": true, "scene": "falling_boxes", "target_bodies": target_bodies, "active_bodies": active_bodies,
		"limit_ms": limit_ms, "hz": PHYSICS_HZ, "measured_ms": median_ms,
		"p95_ms": float(step_stats["p95"]), "passed": valid_load and _within_limit(step_stats, limit_ms),
	}
