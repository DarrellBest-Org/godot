class_name AaaStructure
extends Node3D
## Holds up the `AaaFractureBody` walls and slabs below it in the scene tree as one building: knock out the ground wall
## and what stood on it comes down.
##
## Put walls and slabs anywhere under this node with their sides touching (within `joint_gap`). Nothing is worked out
## and nothing runs until one of them is hit. Then each whole wall counts as one piece and a broken one as all its
## pieces, linked in one `AaaSupportGraph`: by the cut faces inside a wall, and by the area two sides share between
## walls. Static bodies that are not breakable walls are the ground.
##
## A whole wall that loses `open_share` of what held it is cut into held pieces too, so that the part over a hole can
## come down and the rest stay. A whole wall with nothing left under it is cut and dropped.
##
## A lone wall (no `AaaStructure` above it) makes a private one for itself when a hit leaves pieces held.

## Pieces of one wall came down because nothing held them any more, or they carried too much. `point` is their middle in
## the world. One signal per wall and round; a whole wall sends it when its pieces are cut and start to fall.
signal collapsed(point: Vector3, count: int)

const SupportGraph := preload("res://addons/aaa_destruction/support_graph.gd")

## How far apart two sides, or a side and the ground, may be and still touch, in metres.
@export_range(0.001, 0.5, 0.001) var joint_gap := 0.08
## What a joint between two walls holds in shear or pull, as a share of the weaker wall's `link_strength`. One wall
## sitting on another holds as well as solid concrete.
@export_range(0.0, 2.0, 0.05) var joint_strength := 0.5
## Seconds between rounds of cracking, so an overloaded part gives way in steps.
@export_range(0.0, 1.0, 0.01) var crack_interval := 0.05
## Share of its support a whole wall may lose before it is cut into held pieces.
@export_range(0.01, 1.0, 0.01) var open_share := 0.15

## Main-thread milliseconds of the last solve, of the last wall added to the graph (ground, joints and links), and of the
## most expensive round of letting pieces go.
var solve_ms := 0.0
var attach_ms := 0.0
var drop_ms := 0.0

var _solo: AaaFractureBody
var _graph: AaaSupportGraph
var _entries: Dictionary[AaaFractureBody, Dictionary] = {}
var _touched: Dictionary[AaaFractureBody, bool] = {}
var _wait := 0.0


## The private structure of a wall that stands alone.
static func for_wall(body: AaaFractureBody) -> AaaStructure:
	var structure := AaaStructure.new()
	structure.name = "Support"
	structure._solo = body
	return structure


func _ready() -> void:
	set_physics_process(not _touched.is_empty())


## The graph in use, or null while nothing has been hit.
func graph() -> AaaSupportGraph:
	return _graph


## Called by a wall whose pieces changed: it broke, was opened up, was hit again, or came back into the tree.
func touch(body: AaaFractureBody) -> void:
	_touched[body] = true
	set_physics_process(true)


## Called by a wall that leaves the tree. What leaned on it is worked out again.
func forget(body: AaaFractureBody) -> void:
	_touched.erase(body)
	if not _entries.has(body):
		return
	var entry := _entries[body]
	_entries.erase(body)
	if body.collapsed.is_connected(collapsed.emit):
		body.collapsed.disconnect(collapsed.emit)
	if _entries.is_empty():
		_graph = null
		return
	for v in range(int(entry["first"]), int(entry["first"]) + int(entry["count"])):
		_graph.kill(v)
	set_physics_process(true)


func _physics_process(delta: float) -> void:
	_wait = maxf(_wait - delta, 0.0)
	for body: AaaFractureBody in _touched.keys():
		if _sync(body):
			_touched.erase(body)
			_wait = 0.0
	if _graph != null and _graph.is_dirty() and _wait <= 0.0:
		_round()
	if _touched.is_empty() and (_graph == null or not _graph.is_dirty()):
		set_physics_process(false)


## Brings the graph up to date with one wall. False while the wall's own links are still being worked out.
func _sync(body: AaaFractureBody) -> bool:
	var held := body.is_broken and body.has_held_pieces()
	var known := _entries.has(body)
	if held and not (known and bool(_entries[body]["open"])) and not body.support_block_ready():
		return false
	var t0 := Time.get_ticks_usec()
	if _graph == null:
		_graph = SupportGraph.new()
		for wall in _walls():
			_add_whole(wall)
		_note_untouched()
	elif not known:
		_add_whole(body)
	var entry := _entries[body]
	if bool(entry["open"]):
		for i in body.take_lost_pieces():
			if i < int(entry["count"]):
				_graph.kill(int(entry["first"]) + i)
		return true
	if held:
		_open(body, entry)
	elif body.is_broken:
		_graph.kill(int(entry["first"]))
		entry["open"] = true
		entry["count"] = 0
	body.take_lost_pieces()
	attach_ms = (Time.get_ticks_usec() - t0) / 1000.0
	return true


## Before anything is taken out: what holds each whole wall, to tell later how much of it is gone. A wall nothing holds,
## or that is too heavy for what does, was put there on purpose, so it is left alone until it is hit itself.
func _note_untouched() -> void:
	while _graph.is_dirty():
		var odd := _graph.solve()
		for v: int in odd["fallen"] + odd["cracked"]:
			_graph.fix(v)
			for wall: AaaFractureBody in _entries:
				if int(_entries[wall]["first"]) == v:
					_entries[wall]["grounded"] = true
	for wall: AaaFractureBody in _entries:
		_entries[wall]["held"] = _graph.held_by_neighbours(int(_entries[wall]["first"]))


func _walls() -> Array[AaaFractureBody]:
	var out: Array[AaaFractureBody] = []
	if _solo != null:
		out.append(_solo)
		return out
	var queue: Array[Node] = [self]
	while not queue.is_empty():
		for child in (queue.pop_front() as Node).get_children():
			if child is AaaFractureBody:
				out.append(child as AaaFractureBody)
			elif not child is AaaStructure:
				queue.append(child)
	return out


## One wall as a single piece, joined to the walls already in the graph.
func _add_whole(body: AaaFractureBody) -> void:
	var xform := global_transform.affine_inverse() * body.global_transform
	var entry := {
		"first": _graph.add_piece(maxf(body.size.x * body.size.y * body.size.z * body.density, 0.001)
				* SupportGraph.GRAVITY),
		"count": 1, "open": false, "opening": false, "held": 0.0, "grounded": false,
		"xform": xform, "box": (xform * AABB(-body.size * 0.5, body.size)).grow(joint_gap),
		"skins": [SupportGraph.box_skins(body.size)],
	}
	if not body.needs_support or body.has_anchors() or not _ground_sides(body, []).is_empty():
		_graph.set_ground(int(entry["first"]))
		entry["grounded"] = true
	_entries[body] = entry
	if _solo == null:
		body.collapsed.connect(collapsed.emit)
	_join(body, entry)


## Swaps a wall's single piece in the graph for all the pieces it was cut into.
func _open(body: AaaFractureBody, entry: Dictionary) -> void:
	_graph.kill(int(entry["first"]))
	var block := body.support_block()
	var base := _graph.add_block(block)
	var count: int = block["count"]
	entry["first"] = base
	entry["count"] = count
	entry["skins"] = block["skins"]
	entry["open"] = true
	if not body.needs_support:
		for i in count:
			_graph.set_ground(base + i)
	else:
		for i in body.anchored_pieces(block["skins"]):
			_graph.set_ground(base + i)
		var own: Array[RID] = []
		for piece in body.live_chunks():
			own.append(piece.get_rid())
		var sides := _ground_sides(body, own)
		if not sides.is_empty():
			for i in count:
				if body.is_piece_held(i) and _piece_on_ground(body, block["skins"][i], sides, own):
					_graph.set_ground(base + i)
	_join(body, entry)
	for i in count:
		if not body.is_piece_held(i):
			_graph.kill(base + i)


## Links a wall to every wall in the graph whose side lies against one of its own.
func _join(body: AaaFractureBody, entry: Dictionary) -> void:
	var joints: Array = []
	var up := global_basis.orthonormalized().inverse() * Vector3.UP
	for other: AaaFractureBody in _entries:
		var against := _entries[other]
		if other == body or int(against["count"]) == 0 or not (entry["box"] as AABB).intersects(against["box"] as AABB):
			continue
		var strength := minf(body.link_strength, other.link_strength)
		for pair: Array in SupportGraph.touching_sides(body.size, entry["xform"], other.size, against["xform"], joint_gap):
			var normal: Vector3 = pair[2]
			for shared: Array in SupportGraph.shared_areas(entry["skins"], entry["xform"], pair[0], against["skins"],
					against["xform"], pair[1], normal):
				var a := int(entry["first"]) + int(shared[0])
				var b := int(against["first"]) + int(shared[1])
				if _graph.alive[a] and _graph.alive[b]:
					var newtons := float(shared[2]) * strength
					joints.append([a, b, newtons * joint_strength, newtons * SupportGraph.BEARING, normal.dot(up)])
	if not joints.is_empty():
		_graph.add_joints(joints)


## One solve, and everything it brings down.
func _round() -> void:
	var t0 := Time.get_ticks_usec()
	var result := _graph.solve()
	solve_ms = (Time.get_ticks_usec() - t0) / 1000.0
	var cracked: PackedInt32Array = result["cracked"]
	var down: PackedInt32Array = result["fallen"]
	down.append_array(cracked)
	if not cracked.is_empty():
		_wait = crack_interval
	# Everything is read from the graph before any wall is told: a listener may free walls, or this node.
	var falls: Array = []
	if not down.is_empty():
		for body: AaaFractureBody in _entries:
			var entry := _entries[body]
			var first := int(entry["first"])
			var pieces := PackedInt32Array()
			for v in down:
				if v >= first and v < first + int(entry["count"]):
					pieces.append(v - first)
			if pieces.is_empty():
				continue
			falls.append([body, bool(entry["open"]), pieces])
			if not bool(entry["open"]):
				entry["open"] = true
				entry["count"] = 0
	var openings: Array[AaaFractureBody] = []
	for body: AaaFractureBody in _entries:
		var entry := _entries[body]
		if bool(entry["open"]) or bool(entry["opening"]) or bool(entry["grounded"]):
			continue
		var held := _graph.held_by_neighbours(int(entry["first"]))
		if float(entry["held"]) <= 0.0:
			entry["held"] = held  # put there after the first hit
		if held < (1.0 - open_share) * float(entry["held"]):
			entry["opening"] = true
			openings.append(body)
	for body in openings:
		body.open_up()
	t0 = Time.get_ticks_usec()
	for fall: Array in falls:
		if not is_instance_valid(fall[0]):
			continue
		var body: AaaFractureBody = fall[0]
		if bool(fall[1]):
			body.drop_pieces(fall[2] as PackedInt32Array)
		else:
			body.drop_whole()
	drop_ms = maxf(drop_ms, (Time.get_ticks_usec() - t0) / 1000.0)


# --- the ground -----------------------------------------------------------------------------------------------------


## Sides of the wall with something static against them.
func _ground_sides(body: AaaFractureBody, own: Array[RID]) -> PackedInt32Array:
	var out := PackedInt32Array()
	for skin: Array in SupportGraph.box_skins(body.size):
		if _on_ground(body, skin, own):
			out.append(int(skin[0]))
	return out


func _piece_on_ground(body: AaaFractureBody, skins: Array, sides: PackedInt32Array, own: Array[RID]) -> bool:
	for skin: Array in skins:
		if sides.has(int(skin[0])) and _on_ground(body, skin, own):
			return true
	return false


## True when static ground lies within `joint_gap` outside a skin, or up to 0.25 m inside it: walls are often sunk in.
func _on_ground(body: AaaFractureBody, skin: Array, own: Array[RID]) -> bool:
	var side := int(skin[0])
	var normal := SupportGraph.side_normal(side)
	var box := AABB((skin[1] as PackedVector3Array)[0], Vector3.ZERO)
	for p in skin[1] as PackedVector3Array:
		box = box.expand(p)
	var inward := minf(0.25, SupportGraph.side_reach(side, body.size))
	# Pulled in at the edges, so the floor does not count as touching the front of a wall that stands on it.
	var across := Vector3.ONE - normal.abs()
	box.size = (box.size - across * 0.04).max(across * 0.01)
	box.position += across * 0.02
	var shape := BoxShape3D.new()
	shape.size = box.size + normal.abs() * (inward + joint_gap)
	var query := PhysicsShapeQueryParameters3D.new()
	query.shape = shape
	query.transform = body.global_transform * Transform3D(Basis.IDENTITY,
			box.get_center() + normal * (joint_gap - inward) * 0.5)
	query.collision_mask = body.collision_mask
	query.exclude = own
	for hit in get_world_3d().direct_space_state.intersect_shape(query, 16):
		if _is_ground(hit["collider"] as Node, body):
			return true
	return false


func _is_ground(node: Node, body: AaaFractureBody) -> bool:
	if node == null or node is CharacterBody3D or node.has_method(&"surface_at"):
		return false
	var parent := node.get_parent()
	if parent == null or parent.has_method(&"surface_at"):
		return false  # a rubble heap at the wall's foot
	if parent is AaaFractureBody:
		# Walls of this structure are joined in the graph. Walls outside it hold like ground while they stand.
		return parent != body and not _entries.has(parent as AaaFractureBody) \
				and not (_solo == null and is_ancestor_of(parent)) \
				and (not node is RigidBody3D or bool(node.get_meta(&"aaa_held", false)))
	return not node is RigidBody3D
