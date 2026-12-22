class_name AaaFractureBody
extends Node3D
## Breakable convex box backed by Voronoi fracture with relieved concrete cut faces, lazy preparation, dust VFX,
## settling, global live/settled caps, support-removal wake, and rubble-heap support.
##
## Shows the unbroken box as one StaticBody3D with meter-scale UVs matching the fractured outer faces. By default
## (`prepare_on_ready = false`), an untouched wall holds no pieces until its first `break_at()`, which spreads Voronoi
## clipping and cut-face relief across `WorkerThreadPool.add_group_task`, shows an immediate crack decal and dust puff,
## and spreads `ArrayMesh` and `ConvexPolygonShape3D` building across frames (`build_chunks_per_frame`,
## `build_budget_ms`). Setting `prepare_on_ready` keeps eager preparation for walls that must break on the exact frame
## of `break_at()`. Call `await AaaFractureBody.prewarm()` during loading to build shared assets and compile shaders
## and particle pipelines before the first break.
##
## Cut faces use the rubble kit's concrete shader (`fracture_concrete.gdshader` on `rubble_common.gdshaderinc`) while
## collision stays on the simple convex `ConvexPolygonShape3D` hull. Released loose chunks emit a dust and crumb burst
## (off headless), puff dust when big pieces land, prepare wall-foot concrete rubble off-thread and apply it across
## frames, rest on any nearby `RubbleField` heap via `surface_at`, and freeze once still for `settle_time` seconds.
## Global caps bound both loose (`max_live_bodies`) and settled (`max_settled_bodies` / `settled_body_cap`) chunks
## oldest-first; retiring a chunk wakes any settled pieces resting on or above it. Chunks beyond `hold_radius` stay
## fixed until hit and never count against either cap.

const VoronoiFracture := preload("res://addons/aaa_destruction/voronoi_fracture.gd")
const FractureFx := preload("res://addons/aaa_destruction/fracture_fx.gd")

## Emitted when chunks are spawned or released, carrying world-space impact `point` and `chunk_count`.
signal broken(point: Vector3, chunk_count: int)

## Global cap on live loose (unfrozen) RigidBody3D chunks across every AaaFractureBody in the scene.
static var max_live_bodies := 256
static var _live_bodies: Array[RigidBody3D] = []

## Global cap on settled (frozen at rest) RigidBody3D chunks across every AaaFractureBody (oldest retired first; 0 = unbounded).
static var max_settled_bodies := 512
static var _settled_bodies: Array[RigidBody3D] = []

## Maximum simultaneous landing dust puffs per wall so a large collapse stays cheap.
const MAX_LANDING_PUFFS := 10

## Dimensions of the unbroken box in meters, centred on this node.
@export var size := Vector3(4.0, 3.0, 0.3)
@export_range(2, 1000) var chunk_count := 40
@export var rng_seed := 1
## Material density in kg/m^3 (concrete ~2400, brick ~1800, plaster ~1200).
@export_range(10.0, 20000.0, 10.0, "or_greater") var density := 2400.0
@export var outer_material: Material
## Cut-face material. When empty, uses the rubble-kit concrete shader (`fracture_concrete.gdshader`).
@export var inner_material: Material
## Base sRGB colour of the broken concrete and spawned foot rubble (matches RubbleField.concrete_color).
@export var concrete_color := Color(0.6, 0.59, 0.56)
## Wetness of the broken concrete and foot rubble (0 dry, 1 soaked).
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## Cut-face relief amplitude in meters (0 keeps flat Voronoi faces; zero perpendicular to outer edges so neighbours fit).
@export_range(0.0, 0.08, 0.001) var cut_relief := 0.024
## Target edge spacing (meters) for cut-face subdivision when `cut_relief > 0`.
@export_range(0.015, 0.25, 0.005) var cut_subdivide_step := 0.065
## Distance from impact (meters) beyond which chunks stay fixed. 0 releases every chunk.
@export_range(0.0, 100.0, 0.1, "or_greater") var hold_radius := 0.0
## Falloff distance (meters) for blast impulse: factor is `1 / (1 + (d / falloff)^2)`.
@export_range(0.05, 50.0, 0.05, "or_greater") var impulse_falloff := 1.5
## Optional local-space impact clustering (`cluster_radius` > 0 meters, `cluster_share` fraction).
@export var cluster_point := Vector3.ZERO
@export_range(0.0, 20.0, 0.05, "or_greater") var cluster_radius := 0.0
@export_range(0.0, 0.95, 0.05) var cluster_share := 0.6
## Prepare pieces on load (`_ready`) for walls that must break on the exact frame of `break_at()`.
## False (default) prepares lazily on the first hit so untouched walls hold no pieces.
@export var prepare_on_ready := false
## Run Voronoi fracture and cut-face relief across `WorkerThreadPool.add_group_task`.
@export var prepare_in_thread := true
## Maximum chunk meshes and convex collision shapes built on the main thread in one frame.
@export_range(1, 500) var build_chunks_per_frame := 12
## Soft main-thread frame budget (ms) for chunk resource building (always builds at least one chunk per frame).
@export_range(0.5, 50.0, 0.5) var build_budget_ms := 2.0
## Longest bounding-box side (meters) below which loose pieces are freed after `small_piece_lifetime` seconds (0 keeps all).
@export_range(0.0, 2.0, 0.01, "or_greater") var small_piece_size := 0.15
@export_range(0.0, 300.0, 0.5, "or_greater") var small_piece_lifetime := 6.0
## Emit dust and crumb GPUParticles3D on breaks and big-piece landings (always off when headless).
@export var enable_dust := true
## Add a low pile of small concrete rubble and dust bed from `aaa_rubble` at the wall's foot when loose chunks break.
@export var spawn_foot_rubble := true
## Optional `RubbleField` heap (or node with `surface_at`) for settled pieces to rest on; nearby sibling heaps are also detected.
@export var rubble_heap: NodePath
## Seconds a loose piece must stay still before freezing static (0 disables auto-settling).
@export_range(0.0, 30.0, 0.1) var settle_time := 0.7
## Linear speed threshold (m/s) below which a loose piece counts as still.
@export_range(0.005, 2.0, 0.005) var settle_linear_speed := 0.08
## Angular speed threshold (rad/s) below which a loose piece counts as still.
@export_range(0.01, 4.0, 0.01) var settle_angular_speed := 0.15
## Exported global cap on settled chunks across all walls (oldest retired first; 0 disables). Mirrors `max_settled_bodies`.
@export_range(0, 10000) var settled_body_cap: int:
	get:
		return max_settled_bodies
	set(value):
		max_settled_bodies = maxi(value, 0)
		_enforce_settled_cap()
## Minimum chunk extent (meters) and impact speed (m/s) that trigger a landing dust puff.
@export_range(0.05, 2.0, 0.01) var landing_puff_min_size := 0.20
@export_range(0.2, 20.0, 0.1) var landing_puff_min_speed := 1.2
@export_flags_3d_physics var collision_layer := 1
@export_flags_3d_physics var collision_mask := 1

var is_broken := false
## Number of `_process` frames spent building chunk meshes and convex shapes.
var build_frames := 0
## Counters for immediate pre-break reactions, hit dust bursts, and big-piece landing puffs.
var reaction_count := 0
var dust_burst_count := 0
var landing_puff_count := 0

var _intact: StaticBody3D
var _group_task_id := -1
var _group_slots: Array[Dictionary] = []
var _raw_chunks: Array[Dictionary] = []
var _build_cursor := 0
var _prepared: Array[Dictionary] = []
var _pending_hits: Array[Dictionary] = []
var _chunks: Array[RigidBody3D] = []
var _expiring: Array[Array] = []  # [RigidBody3D, remaining_seconds]
var _loose_state: Dictionary[RigidBody3D, Dictionary] = {}
var _active_fx: Array[Node3D] = []
var _heaps: Array[Dictionary] = []  # {"node": Node3D, "has_col": bool, "half": Vector2, "peak": float}
var _foot_rubble: Node3D
var _foot_pending: Node3D
var _foot_task_id := -1
var _foot_data: Dictionary = {}
var _foot_apply_state: Dictionary = {}
var _foot_rubble_delay := -1.0
var _total_triangles := 0
var _monitored_landings := 0


## Builds shared textures, fragment meshes, and materials and compiles fracture shaders, decals, MultiMesh rubble,
## and GPUParticles3D pipelines in a tiny offscreen SubViewport during loading, then frees everything it added.
static func prewarm(parent: Node = null) -> void:
	await FractureFx.prewarm(parent)


func _ready() -> void:
	_build_intact()
	if prepare_on_ready:
		prepare()


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_wait_all_tasks()
		if is_instance_valid(_foot_pending) and _foot_pending.get_parent() == null:
			_foot_pending.free()
			_foot_pending = null
		for spec in _prepared:
			var body: RigidBody3D = spec.get("body")
			if is_instance_valid(body) and body.get_parent() == null:
				body.free()
		_prepared.clear()


func _enter_tree() -> void:
	if not is_broken:
		return
	var valid: Array[RigidBody3D] = []
	for body in _chunks:
		if is_instance_valid(body) and body.get_parent() == self:
			valid.append(body)
			if not body.freeze and not _live_bodies.has(body):
				_live_bodies.append(body)
			elif body.get_meta(&"aaa_settled", false) and not _settled_bodies.has(body):
				_settled_bodies.append(body)
	_chunks = valid
	_enforce_live_cap()
	_enforce_settled_cap()


func _exit_tree() -> void:
	_wait_all_tasks()
	var kept: Array[RigidBody3D] = []
	for body in _chunks:
		if is_instance_valid(body):
			kept.append(body)
			_live_bodies.erase(body)
			_settled_bodies.erase(body)
	_chunks = kept


func _process(delta: float) -> void:
	_tick_fx(delta)
	if _group_task_id != -1 and WorkerThreadPool.is_group_task_completed(_group_task_id):
		_finish_group_task()
	if _build_cursor < _raw_chunks.size():
		_build_assets_step(build_chunks_per_frame, build_budget_ms)
	elif _group_task_id == -1 and _raw_chunks.is_empty() and not _prepared.is_empty() and not _pending_hits.is_empty():
		var hits := _pending_hits.duplicate()
		_pending_hits.clear()
		_execute_break(hits[0]["point"] as Vector3, float(hits[0]["impulse"]))
		for i in range(1, hits.size()):
			_release_held(hits[i]["point"] as Vector3, float(hits[i]["impulse"]))
	_tick_foot_rubble()


func _physics_process(delta: float) -> void:
	if _foot_rubble_delay > 0.0:
		_foot_rubble_delay = maxf(0.0, _foot_rubble_delay - delta)
	_tick_expiring(delta)
	if _loose_state.is_empty():
		return
	var bodies := _loose_state.keys()
	var has_height_only := false
	for h in _heaps:
		if not bool(h["has_col"]):
			has_height_only = true
			break
	for body: RigidBody3D in bodies:
		if not is_instance_valid(body) or body.get_parent() != self or body.freeze:
			_loose_state.erase(body)
			continue
		var state: Dictionary = _loose_state[body]
		state["age"] = float(state["age"]) + delta
		if bool(state["watch_landing"]):
			if landing_puff_count >= MAX_LANDING_PUFFS:
				state["watch_landing"] = false
				if bool(state["monitoring"]):
					state["monitoring"] = false
					_monitored_landings = maxi(_monitored_landings - 1, 0)
					body.set_deferred(&"contact_monitor", false)
			elif not bool(state["monitoring"]) and float(state["age"]) >= 0.08 \
					and _monitored_landings < MAX_LANDING_PUFFS * 2:
				state["monitoring"] = true
				body.contact_monitor = true
				body.max_contacts_reported = 1
				var cb := _on_chunk_body_entered.bind(body)
				if not body.body_entered.is_connected(cb):
					body.body_entered.connect(cb)
				_monitored_landings += 1
		var speed := body.linear_velocity.length()
		var ang := body.angular_velocity.length()
		state["last_speed"] = maxf(speed, float(state["last_speed"]) * 0.65)
		var hull: PackedVector3Array = state["hull"]
		if has_height_only:
			var support := _heap_penetration(body, hull, true)
			if not support.is_empty():
				var sink := float(support["sink"]) - 0.015
				if sink > 0.0:
					if not bool(state["puffed"]) and float(state["extent"]) >= landing_puff_min_size \
							and float(state["last_speed"]) >= landing_puff_min_speed:
						state["puffed"] = true
						_trigger_landing_puff(body, float(state["extent"]))
					body.global_position.y += sink
					if body.linear_velocity.y < 0.0:
						body.linear_velocity.y = 0.0
					body.linear_velocity = Vector3(body.linear_velocity.x * 0.80, body.linear_velocity.y * 0.4,
							body.linear_velocity.z * 0.80)
					body.angular_velocity *= 0.80
					speed = body.linear_velocity.length()
					ang = body.angular_velocity.length()
		if settle_time > 0.0 and float(state["age"]) >= 0.25:
			if speed < settle_linear_speed and ang < settle_angular_speed:
				state["still"] = float(state["still"]) + delta
			else:
				state["still"] = 0.0
			if float(state["still"]) >= settle_time:
				if not _heaps.is_empty():
					var rest_support := _heap_penetration(body, hull, false)
					if not rest_support.is_empty():
						var excess := float(rest_support["sink"]) - 0.02
						if excess > 0.0:
							body.global_position.y += excess
				_freeze_settled(body)


## Starts preparing fracture geometry (spread over `WorkerThreadPool.add_group_task` when `prepare_in_thread` is true).
func prepare() -> void:
	if not _prepared.is_empty() or _group_task_id != -1 or not _raw_chunks.is_empty():
		return
	var cluster := {"point": cluster_point, "radius": cluster_radius, "share": cluster_share} if cluster_radius > 0.0 else {}
	var relief := {"amplitude": cut_relief, "step": cut_subdivide_step} if cut_relief > 0.0 else {}
	var plan := VoronoiFracture.prepare_plan(size, chunk_count, rng_seed, cluster, relief)
	if plan.is_empty():
		return
	var count := (plan["sites"] as PackedVector3Array).size()
	_build_cursor = 0
	build_frames = 0
	if prepare_in_thread:
		_group_slots = []
		_group_slots.resize(count)
		_group_task_id = WorkerThreadPool.add_group_task(VoronoiFracture.run_plan_slot.bind(plan, _group_slots), count)
	else:
		_raw_chunks = []
		for i in count:
			var c := VoronoiFracture.build_chunk_from_plan(plan, i)
			if not c.is_empty():
				_raw_chunks.append(c)
		_build_all_assets()


## True once every chunk mesh and convex collision shape is ready for instant `break_at()`.
func is_prepared() -> bool:
	return _group_task_id == -1 and _raw_chunks.is_empty() and not _prepared.is_empty()


## True while background Voronoi fracture or incremental mesh/shape building is still in progress.
func is_preparing() -> bool:
	return _group_task_id != -1 or _build_cursor < _raw_chunks.size()


## Number of chunk resources currently built and held by this wall (0 on an untouched lazy wall).
func prepared_chunk_count() -> int:
	return _prepared.size()


## Total triangle count across the chunk meshes built for this wall.
func triangle_count() -> int:
	return _total_triangles


## Waits for background fracture preparation to finish and builds any remaining chunk resources synchronously.
func wait_until_prepared() -> void:
	_finish_group_task()
	if _build_cursor < _raw_chunks.size():
		_build_all_assets()


## Breaks the wall at world-space `point` with outward `impulse` (N*s).
## When pieces are ready (or `prepare_on_ready` / synchronous mode is set), swaps in the chunks at once and returns
## how many spawned. When lazy and threaded (default), the first hit starts parallel background preparation, shows an
## immediate crack decal and dust puff, and returns 0; the chunks swap in and emit `broken` a few frames later once built.
func break_at(point: Vector3, impulse: float) -> int:
	if is_broken:
		return _release_held(point, impulse)
	if is_prepared():
		return _execute_break(point, impulse)
	if prepare_in_thread and not prepare_on_ready:
		_pending_hits.append({"point": point, "impulse": impulse})
		_show_immediate_reaction(point)
		prepare()
		return 0
	prepare()
	wait_until_prepared()
	return _execute_break(point, impulse)


## Live loose (unfrozen) RigidBody3D chunks currently tracked across every AaaFractureBody in the tree.
static func live_body_count() -> int:
	_prune_live_bodies()
	return _live_bodies.size()


## Settled (frozen at rest) RigidBody3D chunks currently tracked across every AaaFractureBody in the tree.
static func settled_body_count() -> int:
	_prune_settled_bodies()
	return _settled_bodies.size()


## Retires every tracked loose chunk body (for tests and scene resets).
static func clear_live_bodies() -> void:
	while not _live_bodies.is_empty():
		var body := _live_bodies[0]
		if is_instance_valid(body):
			_retire_body(body, false)
		else:
			_live_bodies.remove_at(0)


## Retires every tracked settled chunk body (for tests and scene resets).
static func clear_settled_bodies() -> void:
	while not _settled_bodies.is_empty():
		var body := _settled_bodies[0]
		if is_instance_valid(body):
			_retire_body(body, false)
		else:
			_settled_bodies.remove_at(0)


## Currently live RigidBody3D chunk nodes owned by this fracture body (loose, settled, and held).
func live_chunks() -> Array[RigidBody3D]:
	var active: Array[RigidBody3D] = []
	for body in _chunks:
		if is_instance_valid(body) and body.get_parent() == self:
			active.append(body)
	_chunks = active
	return _chunks


## Count of fallen loose chunks that have come to rest and frozen static.
func settled_count() -> int:
	var n := 0
	for body in live_chunks():
		n += int(body.get_meta(&"aaa_settled", false))
	return n


## Count of wall chunks still held frozen in place outside `hold_radius`.
func held_count() -> int:
	var n := 0
	for body in live_chunks():
		n += int(body.get_meta(&"aaa_held", false))
	return n


func _build_intact() -> void:
	_intact = StaticBody3D.new()
	_intact.name = "Intact"
	_intact.collision_layer = collision_layer
	_intact.collision_mask = collision_mask
	var mesh_node := MeshInstance3D.new()
	mesh_node.mesh = VoronoiFracture.box_mesh(size, outer_material)
	if outer_material is ShaderMaterial:
		mesh_node.set_instance_shader_parameter(&"chunk_origin", Vector3.ZERO)
	_intact.add_child(mesh_node)
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	col.shape = box
	_intact.add_child(col)
	add_child(_intact)


func _show_immediate_reaction(point: Vector3) -> void:
	reaction_count += 1
	if is_instance_valid(_intact) and _intact.get_node_or_null(^"CrackDecal") == null:
		_intact.add_child(FractureFx.make_crack_decal(to_local(point), size))
	if enable_dust:
		var blast_dir := global_position - point
		var fx := FractureFx.spawn_hit_burst(self, point, blast_dir, 0.5)
		if fx != null:
			_active_fx.append(fx)


func _execute_break(point: Vector3, impulse: float) -> int:
	if _prepared.is_empty():
		return 0
	is_broken = true
	if is_instance_valid(_intact):
		remove_child(_intact)
		_intact.queue_free()
		_intact = null
	_discover_heaps()
	var xform := global_transform
	var spawned := 0
	var loose_count := 0
	var loose_center := Vector3.ZERO
	for spec in _prepared:
		var body: RigidBody3D = spec["body"]
		spec["body"] = null
		if body.collision_layer != collision_layer:
			body.collision_layer = collision_layer
		if body.collision_mask != collision_mask:
			body.collision_mask = collision_mask
		var com_world: Vector3 = xform * (spec["com"] as Vector3)
		var held := hold_radius > 0.0 and com_world.distance_to(point) > hold_radius
		if held:
			body.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
			body.freeze = true
			body.set_meta(&"aaa_held", true)
		add_child(body)
		_chunks.append(body)
		if not held:
			_activate_loose(body, spec["extent"], spec["hull"] as PackedVector3Array, com_world, point, impulse)
			loose_count += 1
			loose_center += com_world
		spawned += 1
	_enforce_live_cap()
	if loose_count > 0:
		var burst_center := loose_center / float(loose_count)
		_on_loose_released(point, burst_center)
	broken.emit(point, spawned)
	return spawned


func _activate_loose(body: RigidBody3D, extent: float, hull: PackedVector3Array, com_world: Vector3,
		point: Vector3, impulse: float) -> void:
	body.set_meta(&"aaa_held", false)
	body.set_meta(&"aaa_settled", false)
	_settled_bodies.erase(body)
	if not _live_bodies.has(body):
		_live_bodies.append(body)
	_apply_blast(body, com_world, point, impulse)
	_schedule_expiry(body, extent)
	var watch := extent >= landing_puff_min_size and landing_puff_count < MAX_LANDING_PUFFS
	_loose_state[body] = {
		"still": 0.0, "age": 0.0, "last_speed": 0.0, "puffed": false,
		"watch_landing": watch, "monitoring": false, "extent": extent, "hull": hull,
	}


func _on_loose_released(point: Vector3, burst_center: Vector3) -> void:
	if enable_dust:
		dust_burst_count += 1
		var fx := FractureFx.spawn_hit_burst(self, burst_center, burst_center - point,
				clampf(minf(size.x, size.y) * 0.42, 0.55, 1.4))
		if fx != null:
			_active_fx.append(fx)
	if spawn_foot_rubble and _foot_rubble == null and _foot_pending == null:
		_start_foot_rubble_async(point)


func _start_foot_rubble_async(point: Vector3) -> void:
	var local_hit := to_local(point)
	var exit_sign := -1.0 if local_hit.z >= 0.0 else 1.0
	var width_m := clampf(hold_radius * 2.5 if hold_radius > 0.0 else size.x * 0.9, 1.5, size.x * 1.15)
	var depth_m := clampf(maxf(size.z * 4.5, 2.0), 1.5, 2.8)
	var foot_local := Vector3(
		clampf(local_hit.x, -size.x * 0.35, size.x * 0.35),
		-size.y * 0.5,
		exit_sign * (size.z * 0.5 + depth_m * 0.40),
	)
	_foot_pending = FractureFx.make_deferred_foot_rubble(foot_local, width_m, depth_m, rng_seed, concrete_color, wetness)
	_foot_rubble_delay = 0.45
	_foot_data = {}
	_foot_apply_state = {}
	var field := _foot_pending
	_foot_task_id = WorkerThreadPool.add_task(func() -> void:
		_foot_data = field.call(&"prepare_offline_data"))


func _tick_foot_rubble() -> void:
	if _foot_task_id != -1 and WorkerThreadPool.is_task_completed(_foot_task_id):
		WorkerThreadPool.wait_for_task_completion(_foot_task_id)
		_foot_task_id = -1
	if _foot_pending == null or _foot_task_id != -1 or _foot_rubble_delay > 0.0 or _foot_data.is_empty():
		return
	if _foot_pending.get_parent() == null:
		if not is_inside_tree():
			return
		add_child(_foot_pending)
	var done := bool(_foot_pending.call(&"apply_prepared_step", _foot_data, _foot_apply_state))
	if done:
		_foot_rubble = _foot_pending
		_foot_pending = null
		_foot_data = {}
		_foot_apply_state = {}
		_register_heap(_foot_rubble)


func _finish_group_task() -> void:
	if _group_task_id == -1:
		return
	WorkerThreadPool.wait_for_group_task_completion(_group_task_id)
	_group_task_id = -1
	_raw_chunks = []
	for c in _group_slots:
		if not c.is_empty():
			_raw_chunks.append(c)
	_group_slots = []


func _wait_all_tasks() -> void:
	_finish_group_task()
	if _foot_task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_foot_task_id)
		_foot_task_id = -1


func _resolved_inner_material() -> Material:
	if inner_material != null:
		return inner_material
	var floor_y := global_position.y - size.y * 0.5 if is_inside_tree() else 0.0
	return FractureFx.inner_concrete_material(concrete_color, wetness, floor_y)


func _build_assets_step(max_chunks: int, budget_ms: float) -> void:
	var inner_mat := _resolved_inner_material()
	var t0 := Time.get_ticks_usec()
	var built := 0
	var total := _raw_chunks.size()
	while _build_cursor < total and built < max_chunks:
		_append_prepared_chunk(_raw_chunks[_build_cursor], inner_mat)
		_build_cursor += 1
		built += 1
		if built >= 1 and (Time.get_ticks_usec() - t0) / 1000.0 >= budget_ms:
			break
	if built > 0:
		build_frames += 1
	if _build_cursor >= total:
		_raw_chunks.clear()
		_build_cursor = 0


func _build_all_assets() -> void:
	var inner_mat := _resolved_inner_material()
	while _build_cursor < _raw_chunks.size():
		_append_prepared_chunk(_raw_chunks[_build_cursor], inner_mat)
		_build_cursor += 1
	if not _raw_chunks.is_empty():
		build_frames += 1
	_raw_chunks.clear()
	_build_cursor = 0


func _append_prepared_chunk(chunk: Dictionary, inner_mat: Material) -> void:
	var com: Vector3 = chunk["center_of_mass"]
	var src: PackedVector3Array = chunk["hull_points"]
	if src.size() < 4:
		return
	var hull := PackedVector3Array()
	hull.resize(src.size())
	for i in src.size():
		hull[i] = src[i] - com
	var extent := (chunk["bounds"] as AABB).get_longest_axis_size()
	var shape := ConvexPolygonShape3D.new()
	shape.margin = minf(0.002, extent * 0.05)
	shape.points = hull
	var mesh := VoronoiFracture.chunk_mesh(chunk, outer_material, inner_mat, true)
	var body := RigidBody3D.new()
	body.name = "Chunk_%d" % _prepared.size()
	body.collision_layer = collision_layer
	body.collision_mask = collision_mask
	body.mass = maxf(float(chunk["volume"]) * density, 0.001)
	body.set_meta(&"aaa_extent", extent)
	body.set_meta(&"aaa_hull", hull)
	body.transform = Transform3D(Basis.IDENTITY, com)
	var mesh_node := MeshInstance3D.new()
	mesh_node.mesh = mesh
	mesh_node.set_instance_shader_parameter(&"chunk_origin", com)
	body.add_child(mesh_node)
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	@warning_ignore("integer_division")
	_total_triangles += (chunk["triangles"] as PackedInt32Array).size() / 3
	_prepared.append({
		"body": body, "mesh": mesh, "shape": shape, "com": com, "hull": hull,
		"mass": body.mass, "extent": extent,
	})


func _release_held(point: Vector3, impulse: float) -> int:
	var released := 0
	var loose_center := Vector3.ZERO
	for body in live_chunks():
		if not body.freeze:
			continue
		if hold_radius > 0.0 and body.global_position.distance_to(point) > hold_radius:
			continue
		body.freeze = false
		body.sleeping = false
		var extent := float(body.get_meta(&"aaa_extent", 0.0))
		var hull: PackedVector3Array = body.get_meta(&"aaa_hull", PackedVector3Array())
		_activate_loose(body, extent, hull, body.global_position, point, impulse)
		loose_center += body.global_position
		released += 1
	if released > 0:
		_enforce_live_cap()
		_on_loose_released(point, loose_center / float(released))
		broken.emit(point, released)
	return released


func _on_chunk_body_entered(other: Node, body: RigidBody3D) -> void:
	if not _loose_state.has(body) or other == null or other.get_parent() == self:
		return
	var state: Dictionary = _loose_state[body]
	if bool(state["puffed"]) or float(state["age"]) < 0.08:
		return
	if float(state["last_speed"]) < landing_puff_min_speed:
		return
	state["puffed"] = true
	state["watch_landing"] = false
	if bool(state["monitoring"]):
		state["monitoring"] = false
		_monitored_landings = maxi(_monitored_landings - 1, 0)
		body.set_deferred(&"contact_monitor", false)
	_trigger_landing_puff(body, float(state["extent"]))


func _trigger_landing_puff(body: RigidBody3D, extent: float) -> void:
	landing_puff_count += 1
	if not enable_dust or _active_fx.size() >= MAX_LANDING_PUFFS + 2:
		return
	var fx := FractureFx.spawn_landing_puff(self, body.global_position - Vector3(0.0, extent * 0.22, 0.0), extent)
	if fx != null:
		_active_fx.append(fx)


func _freeze_settled(body: RigidBody3D) -> void:
	body.linear_velocity = Vector3.ZERO
	body.angular_velocity = Vector3.ZERO
	body.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
	body.freeze = true
	var st: Dictionary = _loose_state.get(body, {})
	if bool(st.get("monitoring", false)):
		_monitored_landings = maxi(_monitored_landings - 1, 0)
		body.set_deferred(&"contact_monitor", false)
	body.set_meta(&"aaa_settled", true)
	_live_bodies.erase(body)
	_loose_state.erase(body)
	if not _settled_bodies.has(body):
		_settled_bodies.append(body)
	_enforce_settled_cap()


## Wakes a previously settled chunk so gravity and physics act on it again (e.g. when its support is retired).
func _wake_settled(body: RigidBody3D) -> void:
	if not is_instance_valid(body) or body.get_parent() != self or not body.get_meta(&"aaa_settled", false):
		return
	body.set_meta(&"aaa_settled", false)
	_settled_bodies.erase(body)
	body.freeze = false
	body.sleeping = false
	if not _live_bodies.has(body):
		_live_bodies.append(body)
	var extent := float(body.get_meta(&"aaa_extent", 0.0))
	var hull: PackedVector3Array = body.get_meta(&"aaa_hull", PackedVector3Array())
	_loose_state[body] = {
		"still": 0.0, "age": 0.0, "last_speed": 0.0, "puffed": true,
		"watch_landing": false, "monitoring": false, "extent": extent, "hull": hull,
	}


func _discover_heaps() -> void:
	_heaps.clear()
	if not rubble_heap.is_empty():
		var explicit := get_node_or_null(rubble_heap) as Node3D
		if explicit != null:
			_register_heap(explicit)
	if is_instance_valid(_foot_rubble):
		_register_heap(_foot_rubble)
	var parent := get_parent()
	if parent != null:
		for child in parent.get_children():
			if child != self and child is Node3D and child.has_method(&"surface_at"):
				_register_heap(child as Node3D)


func _register_heap(node: Node3D) -> void:
	if not is_instance_valid(node) or not node.has_method(&"surface_at"):
		return
	for entry in _heaps:
		if entry["node"] == node:
			return
	var fp: Variant = node.get(&"footprint")
	var half: Vector2 = (fp as Vector2) * 0.55 if fp is Vector2 else Vector2(10.0, 10.0)
	var pk: Variant = node.get(&"peak_height")
	var peak := float(pk) if pk is float or pk is int else 2.0
	_heaps.append({
		"node": node, "has_col": node.get_node_or_null(^"Collision") != null,
		"half": half, "peak": peak,
	})


## Deepest penetration (m) of any hull vertex below nearby rubble heaps' `surface_at`.
func _heap_penetration(body: RigidBody3D, hull: PackedVector3Array, height_only_only: bool) -> Dictionary:
	if _heaps.is_empty():
		return {}
	var xform := body.global_transform
	var best_sink := -INF
	var over_any := false
	var extent := float(body.get_meta(&"aaa_extent", 0.5))
	for entry in _heaps:
		if height_only_only and bool(entry["has_col"]):
			continue
		var heap: Node3D = entry["node"]
		if not is_instance_valid(heap) or not heap.is_inside_tree():
			continue
		var inv := heap.global_transform.affine_inverse()
		var c_loc := inv * body.global_position
		var half: Vector2 = entry["half"]
		if absf(c_loc.x) > half.x + extent or absf(c_loc.z) > half.y + extent \
				or c_loc.y > float(entry["peak"]) + extent + 0.1:
			continue
		if float(heap.call(&"surface_at", c_loc.x, c_loc.z)) > 0.001:
			over_any = true
		var sample_pts := hull if not hull.is_empty() else PackedVector3Array([Vector3.ZERO])
		for p in sample_pts:
			var wp := xform * p
			var lp := inv * wp
			var h := float(heap.call(&"surface_at", lp.x, lp.z))
			if h <= 0.001:
				continue
			over_any = true
			var wy := (heap.global_transform * Vector3(lp.x, h, lp.z)).y
			var sink := wy - wp.y
			if sink > best_sink:
				best_sink = sink
	return {"sink": maxf(best_sink, 0.0)} if over_any else {}


func _tick_fx(delta: float) -> void:
	if _active_fx.is_empty():
		return
	var keep: Array[Node3D] = []
	for fx in _active_fx:
		if not is_instance_valid(fx):
			continue
		var left := float(fx.get_meta(&"aaa_fx_ttl", 0.0)) - delta
		if left <= 0.0:
			if fx.get_parent() == self:
				remove_child(fx)
			fx.queue_free()
		else:
			fx.set_meta(&"aaa_fx_ttl", left)
			keep.append(fx)
	_active_fx = keep


func _tick_expiring(delta: float) -> void:
	if _expiring.is_empty():
		return
	var due: Array[RigidBody3D] = []
	var keep: Array[Array] = []
	for entry in _expiring:
		var body: RigidBody3D = entry[0]
		if not is_instance_valid(body) or body.get_parent() != self:
			continue
		var left := float(entry[1]) - delta
		if left <= 0.0:
			due.append(body)
		else:
			keep.append([body, left])
	_expiring = keep
	for body in due:
		_retire_chunk(body, true)


func _apply_blast(body: RigidBody3D, com_world: Vector3, point: Vector3, impulse: float) -> void:
	if is_zero_approx(impulse):
		return
	var offset := com_world - point
	var dist := offset.length()
	var dir := offset / dist if dist > 1e-4 else Vector3.UP
	var scaled := dist / maxf(impulse_falloff, 0.01)
	body.apply_central_impulse(dir * (impulse / (1.0 + scaled * scaled)))


func _schedule_expiry(body: RigidBody3D, extent: float) -> void:
	if small_piece_size > 0.0 and extent < small_piece_size:
		_expiring.append([body, small_piece_lifetime])


## Removes a chunk from all tracking arrays and the scene tree. When `wake_supported` is true, wakes any settled
## chunks (across all walls) resting on or stacked above the removed chunk so nothing stays frozen in mid-air.
func _retire_chunk(body: RigidBody3D, wake_supported: bool = true) -> void:
	var has_box := false
	var removed_box := AABB()
	if wake_supported and is_instance_valid(body) and body.is_inside_tree():
		removed_box = _chunk_world_aabb(body)
		has_box = true
	if is_instance_valid(body):
		var st: Dictionary = _loose_state.get(body, {})
		if bool(st.get("monitoring", false)):
			_monitored_landings = maxi(_monitored_landings - 1, 0)
			body.set_deferred(&"contact_monitor", false)
		_live_bodies.erase(body)
		_settled_bodies.erase(body)
		_loose_state.erase(body)
		_chunks.erase(body)
	var keep_exp: Array[Array] = []
	for entry in _expiring:
		var cand: RigidBody3D = entry[0]
		if is_instance_valid(cand) and cand != body:
			keep_exp.append(entry)
	_expiring = keep_exp
	if is_instance_valid(body):
		if body.get_parent() == self:
			remove_child(body)
		body.queue_free()
	if has_box:
		_wake_supported_above(removed_box, body)


static func _chunk_world_aabb(body: RigidBody3D) -> AABB:
	var hull: PackedVector3Array = body.get_meta(&"aaa_hull", PackedVector3Array())
	var xform := body.global_transform
	if hull.is_empty():
		var ext := maxf(float(body.get_meta(&"aaa_extent", 0.2)), 0.05)
		return AABB(body.global_position - Vector3.ONE * (ext * 0.5), Vector3.ONE * ext)
	var box := AABB(xform * hull[0], Vector3.ZERO)
	for i in range(1, hull.size()):
		box = box.expand(xform * hull[i])
	return box


## Transitively wakes settled chunks resting on or stacked above `removed_box` across every AaaFractureBody.
static func _wake_supported_above(removed_box: AABB, ignore: RigidBody3D) -> void:
	_prune_settled_bodies()
	if _settled_bodies.is_empty():
		return
	var queue: Array[AABB] = [removed_box]
	var woke_any := false
	while not queue.is_empty():
		var box: AABB = queue.pop_front()
		var probe := AABB(
			Vector3(box.position.x - 0.02, box.position.y + 0.02, box.position.z - 0.02),
			Vector3(box.size.x + 0.04, box.size.y + 0.08, box.size.z + 0.04),
		)
		var snapshot := _settled_bodies.duplicate()
		for cand: RigidBody3D in snapshot:
			if cand == ignore or not is_instance_valid(cand) or not cand.is_inside_tree():
				continue
			if not cand.get_meta(&"aaa_settled", false):
				continue
			var cbox := _chunk_world_aabb(cand)
			if cbox.intersects(probe) and cbox.position.y >= box.position.y + 0.02 \
					and cbox.position.y <= box.end.y + 0.08:
				var owner := cand.get_parent()
				if owner is AaaFractureBody:
					(owner as AaaFractureBody)._wake_settled(cand)
					queue.append(cbox)
					woke_any = true
	if woke_any:
		_enforce_live_cap()


static func _retire_body(body: RigidBody3D, wake_supported: bool = true) -> void:
	if not is_instance_valid(body):
		_prune_live_bodies()
		_prune_settled_bodies()
		return
	var parent := body.get_parent()
	if parent is AaaFractureBody:
		(parent as AaaFractureBody)._retire_chunk(body, wake_supported)
		return
	_live_bodies.erase(body)
	_settled_bodies.erase(body)
	if parent != null:
		parent.remove_child(body)
	body.queue_free()


static func _prune_live_bodies() -> void:
	var kept: Array[RigidBody3D] = []
	for body in _live_bodies:
		if is_instance_valid(body) and not body.freeze and (body.is_inside_tree()
				or (body.get_parent() != null and body.get_parent().is_inside_tree())):
			kept.append(body)
	_live_bodies = kept


static func _prune_settled_bodies() -> void:
	var kept: Array[RigidBody3D] = []
	for body in _settled_bodies:
		if is_instance_valid(body) and body.freeze and body.get_meta(&"aaa_settled", false) and (body.is_inside_tree()
				or (body.get_parent() != null and body.get_parent().is_inside_tree())):
			kept.append(body)
	_settled_bodies = kept


static func _enforce_live_cap() -> void:
	_prune_live_bodies()
	var cap := maxi(max_live_bodies, 0)
	while _live_bodies.size() > cap:
		_retire_body(_live_bodies[0], true)


static func _enforce_settled_cap() -> void:
	_prune_settled_bodies()
	if max_settled_bodies <= 0:
		return
	while _settled_bodies.size() > max_settled_bodies:
		_retire_body(_settled_bodies[0], true)
