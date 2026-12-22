class_name AaaFractureBody
extends Node3D
## Breakable convex box backed by pre-computed Voronoi fracture.
##
## Shows the unbroken box as one StaticBody3D with meter-scale UVs matching the fractured outer faces. Fracture geometry
## is prepared ahead of time (on WorkerThreadPool by default, or synchronously in `_ready`), so `break_at()` does no
## fracture work: it swaps the box for RigidBody3D chunks with ConvexPolygonShape3D collision, mass `volume * density`,
## and an outward impulse falling off with distance. Chunks beyond `hold_radius` stay fixed until hit and never count
## against the global `max_live_bodies` cap (which bounds loose dynamic chunks across all instances, retiring the oldest
## first). Small loose pieces expire after `small_piece_lifetime` seconds; reparenting preserves chunk tracking.

const VoronoiFracture := preload("res://addons/aaa_destruction/voronoi_fracture.gd")

## Emitted when chunks are spawned or released, carrying world-space impact `point` and `chunk_count`.
signal broken(point: Vector3, chunk_count: int)

## Global cap on live loose (unfrozen) RigidBody3D chunks across every AaaFractureBody in the scene.
static var max_live_bodies := 256
static var _live_bodies: Array[RigidBody3D] = []

## Dimensions of the unbroken box in meters, centred on this node.
@export var size := Vector3(4.0, 3.0, 0.3)
@export_range(2, 1000) var chunk_count := 40
@export var rng_seed := 1
## Material density in kg/m^3 (concrete ~2400, brick ~1800, plaster ~1200).
@export_range(10.0, 20000.0, 10.0, "or_greater") var density := 2400.0
@export var outer_material: Material
@export var inner_material: Material
## Distance from impact (meters) beyond which chunks stay fixed. 0 releases every chunk.
@export_range(0.0, 100.0, 0.1, "or_greater") var hold_radius := 0.0
## Falloff distance (meters) for blast impulse: factor is `1 / (1 + (d / falloff)^2)`.
@export_range(0.05, 50.0, 0.05, "or_greater") var impulse_falloff := 1.5
## Optional local-space impact clustering (`cluster_radius` > 0 meters, `cluster_share` fraction).
@export var cluster_point := Vector3.ZERO
@export_range(0.0, 20.0, 0.05, "or_greater") var cluster_radius := 0.0
@export_range(0.0, 0.95, 0.05) var cluster_share := 0.6
## Prepare Voronoi geometry on WorkerThreadPool in `_ready()`.
@export var prepare_in_thread := true
## Longest bounding-box side (meters) below which loose pieces are freed after `small_piece_lifetime` seconds (0 keeps all).
@export_range(0.0, 2.0, 0.01, "or_greater") var small_piece_size := 0.15
@export_range(0.0, 300.0, 0.5, "or_greater") var small_piece_lifetime := 6.0
@export_flags_3d_physics var collision_layer := 1
@export_flags_3d_physics var collision_mask := 1

var is_broken := false

var _intact: StaticBody3D
var _task_id := -1
var _raw_chunks: Array[Dictionary] = []
var _prepared: Array[Dictionary] = []
var _chunks: Array[RigidBody3D] = []
var _expiring: Array[Array] = []  # [RigidBody3D, remaining_seconds]


func _ready() -> void:
	_build_intact()
	prepare()


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_wait_task()


func _enter_tree() -> void:
	if not is_broken:
		return
	var valid: Array[RigidBody3D] = []
	for body in _chunks:
		if is_instance_valid(body) and body.get_parent() == self:
			valid.append(body)
			if not body.freeze and not _live_bodies.has(body):
				_live_bodies.append(body)
	_chunks = valid
	_enforce_live_cap()


func _exit_tree() -> void:
	_wait_task()
	var kept: Array[RigidBody3D] = []
	for body in _chunks:
		if is_instance_valid(body):
			kept.append(body)
			_live_bodies.erase(body)
	_chunks = kept


func _process(_delta: float) -> void:
	if _task_id != -1 and WorkerThreadPool.is_task_completed(_task_id):
		_wait_task()
		_build_assets()


func _physics_process(delta: float) -> void:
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
		_retire_chunk(body)


## Starts preparing fracture geometry ahead of time so `break_at()` does no fracture work.
func prepare() -> void:
	if not _prepared.is_empty() or _task_id != -1:
		return
	var box := size
	var count := chunk_count
	var seed_val := rng_seed
	var cluster := {"point": cluster_point, "radius": cluster_radius, "share": cluster_share} if cluster_radius > 0.0 else {}
	if prepare_in_thread:
		_task_id = WorkerThreadPool.add_task(func() -> void:
			_raw_chunks = VoronoiFracture.fracture(box, count, seed_val, cluster))
	else:
		_raw_chunks = VoronoiFracture.fracture(box, count, seed_val, cluster)
		_build_assets()


## True once chunk meshes and collision shapes are ready for instant `break_at()`.
func is_prepared() -> bool:
	if _task_id != -1 and WorkerThreadPool.is_task_completed(_task_id):
		_wait_task()
		_build_assets()
	return not _prepared.is_empty()


## Waits for background fracture preparation to finish and builds chunk resources.
func wait_until_prepared() -> void:
	_wait_task()
	if _prepared.is_empty() and not _raw_chunks.is_empty():
		_build_assets()


## Swaps the unbroken box for RigidBody3D chunks at world-space `point` with outward `impulse` (N*s). On an already
## broken body with held chunks, releases frozen chunks within `hold_radius`. Returns chunks spawned or released.
func break_at(point: Vector3, impulse: float) -> int:
	if is_broken:
		return _release_held(point, impulse)
	wait_until_prepared()
	if _prepared.is_empty():
		prepare()
		wait_until_prepared()
	if _prepared.is_empty():
		return 0
	is_broken = true
	if is_instance_valid(_intact):
		remove_child(_intact)
		_intact.queue_free()
		_intact = null
	var xform := global_transform
	var spawned := 0
	for spec in _prepared:
		var body := RigidBody3D.new()
		body.name = "Chunk_%d" % spawned
		body.collision_layer = collision_layer
		body.collision_mask = collision_mask
		body.mass = spec["mass"]
		body.set_meta(&"aaa_extent", spec["extent"])
		body.transform = Transform3D(Basis.IDENTITY, spec["com"] as Vector3)
		var mesh_node := MeshInstance3D.new()
		mesh_node.mesh = spec["mesh"]
		body.add_child(mesh_node)
		var col := CollisionShape3D.new()
		col.shape = spec["shape"]
		body.add_child(col)
		var com_world: Vector3 = xform * (spec["com"] as Vector3)
		var held := hold_radius > 0.0 and com_world.distance_to(point) > hold_radius
		if held:
			body.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
			body.freeze = true
		add_child(body)
		_chunks.append(body)
		if not held:
			_live_bodies.append(body)
			_apply_blast(body, com_world, point, impulse)
			_schedule_expiry(body, spec["extent"])
		spawned += 1
	_enforce_live_cap()
	broken.emit(point, spawned)
	return spawned


## Live loose (unfrozen) RigidBody3D chunks currently tracked across every AaaFractureBody in the tree.
static func live_body_count() -> int:
	_prune_live_bodies()
	return _live_bodies.size()


## Retires every tracked loose chunk body (for tests and scene resets).
static func clear_live_bodies() -> void:
	while not _live_bodies.is_empty():
		var body := _live_bodies[0]
		if is_instance_valid(body):
			_retire_body(body)
		else:
			_live_bodies.remove_at(0)


## Currently live RigidBody3D chunk nodes owned by this fracture body (both loose and held).
func live_chunks() -> Array[RigidBody3D]:
	var active: Array[RigidBody3D] = []
	for body in _chunks:
		if is_instance_valid(body) and body.get_parent() == self:
			active.append(body)
	_chunks = active
	return _chunks


func _build_intact() -> void:
	_intact = StaticBody3D.new()
	_intact.name = "Intact"
	_intact.collision_layer = collision_layer
	_intact.collision_mask = collision_mask
	var mesh_node := MeshInstance3D.new()
	mesh_node.mesh = VoronoiFracture.box_mesh(size, outer_material)
	_intact.add_child(mesh_node)
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	col.shape = box
	_intact.add_child(col)
	add_child(_intact)


func _wait_task() -> void:
	if _task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_task_id)
		_task_id = -1


func _build_assets() -> void:
	_prepared.clear()
	for chunk in _raw_chunks:
		var com: Vector3 = chunk["center_of_mass"]
		var src: PackedVector3Array = chunk["hull_points"]
		if src.size() < 4:
			continue
		var hull := PackedVector3Array()
		hull.resize(src.size())
		for i in src.size():
			hull[i] = src[i] - com
		var extent := (chunk["bounds"] as AABB).get_longest_axis_size()
		var shape := ConvexPolygonShape3D.new()
		shape.margin = minf(0.002, extent * 0.05)
		shape.points = hull
		_prepared.append({
			"mesh": VoronoiFracture.chunk_mesh(chunk, outer_material, inner_material, true),
			"shape": shape, "com": com,
			"mass": maxf(float(chunk["volume"]) * density, 0.001),
			"extent": extent,
		})
	_raw_chunks.clear()


func _release_held(point: Vector3, impulse: float) -> int:
	var released := 0
	for body in live_chunks():
		if not body.freeze:
			continue
		if hold_radius > 0.0 and body.global_position.distance_to(point) > hold_radius:
			continue
		body.freeze = false
		if not _live_bodies.has(body):
			_live_bodies.append(body)
		_apply_blast(body, body.global_position, point, impulse)
		_schedule_expiry(body, float(body.get_meta(&"aaa_extent", 0.0)))
		released += 1
	if released > 0:
		_enforce_live_cap()
		broken.emit(point, released)
	return released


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


## Removes a chunk from `_chunks`, `_live_bodies`, `_expiring`, and the scene tree at the moment it is retired.
func _retire_chunk(body: RigidBody3D) -> void:
	if is_instance_valid(body):
		_live_bodies.erase(body)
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


static func _retire_body(body: RigidBody3D) -> void:
	if not is_instance_valid(body):
		_prune_live_bodies()
		return
	var parent := body.get_parent()
	if parent is AaaFractureBody:
		(parent as AaaFractureBody)._retire_chunk(body)
		return
	_live_bodies.erase(body)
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


static func _enforce_live_cap() -> void:
	_prune_live_bodies()
	var cap := maxi(max_live_bodies, 0)
	while _live_bodies.size() > cap:
		_retire_body(_live_bodies[0])
