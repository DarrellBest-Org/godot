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
## The first hit adds the walls to the graph, `WALLS_PER_TICK` in each physics tick, so a large building does not stop
## the game. Hits that land meanwhile wait until all walls are in, and then count together.
##
## A whole wall that loses `open_share` of what held it is cut into held pieces too, so that the part over a hole can
## come down and the rest stay. A whole wall with nothing left under it is cut and dropped.
##
## A lone wall (no `AaaStructure` above it) makes a private one for itself when a hit leaves pieces held.

## Pieces of one wall came down because nothing held them any more, or they carried too much. `point` is their middle in
## the world. One signal per wall and round; a whole wall sends it when its pieces are cut and start to fall.
signal collapsed(point: Vector3, count: int)

const SupportGraph := preload("res://addons/aaa_destruction/support_graph.gd")
## A number and not a time budget, so the same hits give the same collapse on a slow and on a fast machine.
const WALLS_PER_TICK := 16
## Side of the cells that walls are looked up by, in metres, and how many cells a wall may lie in. A larger one is
## compared with every wall instead.
const CELL := 4.0
const MOST_CELLS := 64

enum Ground { NO, YES, UNSURE }

## How far apart two sides, or a side and the ground, may be and still touch, in metres.
@export_range(0.001, 0.5, 0.001) var joint_gap := 0.08
## What a joint between two walls holds in shear or pull, as a share of the weaker wall's `link_strength`. One wall
## sitting on another holds as well as solid concrete.
@export_range(0.0, 2.0, 0.05) var joint_strength := 0.5
## Seconds between rounds of cracking, so an overloaded part gives way in steps.
@export_range(0.0, 1.0, 0.01) var crack_interval := 0.05
## Share of its support a whole wall may lose before it is cut into held pieces.
@export_range(0.01, 1.0, 0.01) var open_share := 0.15

## Main-thread milliseconds of the last solve, of the last broken wall whose pieces went into the graph (ground, joints
## and links), of the most expensive round of letting pieces go, and of the most expensive physics tick in all.
var solve_ms := 0.0
var attach_ms := 0.0
var drop_ms := 0.0
var tick_ms := 0.0

var _solo: AaaFractureBody
var _graph: AaaSupportGraph
var _entries: Dictionary[AaaFractureBody, Dictionary] = {}
var _touched: Dictionary[AaaFractureBody, bool] = {}
var _adding: Array[Dictionary] = []  # every wall there was at the first hit, until all are in the graph
var _added := 0
var _gone: Array[Dictionary] = []  # walls that left the tree meanwhile
var _cells: Dictionary[Vector3i, Array] = {}  # the entries in the graph by where they are
var _wide: Array[Dictionary] = []  # those too large for that
var _made := 0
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
		_adding.clear()
		_gone.clear()
		_cells.clear()
		_wide.clear()
		return
	set_physics_process(true)
	if _adding.is_empty():
		_take_out(entry)
	else:
		_gone.append(entry)  # it still held others up when the first hit came


func _physics_process(delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	_tick(delta)
	tick_ms = maxf(tick_ms, (Time.get_ticks_usec() - t0) / 1000.0)


func _tick(delta: float) -> void:
	_wait = maxf(_wait - delta, 0.0)
	if _graph == null and not _touched.is_empty():
		_graph = SupportGraph.new()
		for wall in _walls():
			_adding.append(_note(wall))
		_added = 0
	if not _adding.is_empty() and not _add_some():
		return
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
	if not known:
		_add_whole(_note(body))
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


## Adds the next few of the walls there were at the first hit. True once all are in and the hits can count.
func _add_some() -> bool:
	var to := mini(_added + WALLS_PER_TICK, _adding.size())
	while _added < to:
		_add_whole(_adding[_added])
		_added += 1
	if _added < _adding.size():
		return false
	_note_untouched()
	_adding.clear()
	for entry in _gone:
		_take_out(entry)
	_gone.clear()
	return true


## Before anything is taken out: what holds each whole wall, to tell later how much of it is gone. A wall nothing holds,
## or that is too heavy for what does, was put there on purpose, so it is left alone until it is hit itself.
func _note_untouched() -> void:
	# Every wall is one piece still, numbered in the order they were added.
	while _graph.is_dirty():
		var odd := _graph.solve()
		for v: int in odd["fallen"] + odd["cracked"]:
			_graph.fix(v)
			_adding[v]["grounded"] = true
	for entry in _adding:
		entry["held"] = _graph.held_by_neighbours(int(entry["first"]))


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


## All the graph needs to know about a whole wall, so that it can be added after the wall itself is gone.
func _note(body: AaaFractureBody) -> Dictionary:
	var xform := global_transform.affine_inverse() * body.global_transform
	_made += 1
	var entry := {
		"first": -1, "count": 1, "open": false, "opening": false, "held": 0.0, "grounded": false,
		"number": _made, "body": body.get_instance_id(), "size": body.size, "global": body.global_transform,
		"mask": body.collision_mask, "strength": body.link_strength,
		"fixed": not body.needs_support or body.has_anchors(),
		"weight": maxf(body.size.x * body.size.y * body.size.z * body.density, 0.001) * SupportGraph.GRAVITY,
		"xform": xform, "box": (xform * AABB(-body.size * 0.5, body.size)).grow(joint_gap),
	}
	_entries[body] = entry
	if _solo == null:
		body.collapsed.connect(collapsed.emit)
	return entry


## One wall as a single piece, joined to the walls already in the graph.
func _add_whole(entry: Dictionary) -> void:
	entry["first"] = _graph.add_piece(entry["weight"])
	entry["skins"] = [SupportGraph.box_skins(entry["size"])]
	entry["sides"] = SupportGraph.box_sides(entry["size"], entry["xform"])
	if bool(entry["fixed"]) or _touches_ground(entry):
		_graph.set_ground(int(entry["first"]))
		entry["grounded"] = true
	_join(entry)
	var cells := _cells_of(entry["box"])
	if cells.is_empty():
		_wide.append(entry)
	for cell in cells:
		if not _cells.has(cell):
			_cells[cell] = []
		_cells[cell].append(entry)


## Takes a wall that is gone out of the graph.
func _take_out(entry: Dictionary) -> void:
	for v in range(int(entry["first"]), int(entry["first"]) + int(entry["count"])):
		_graph.kill(v)
	var cells := _cells_of(entry["box"])
	if cells.is_empty():
		_erase(_wide, entry)
	for cell in cells:
		_erase(_cells[cell], entry)
		if _cells[cell].is_empty():
			_cells.erase(cell)


static func _erase(list: Array, entry: Dictionary) -> void:
	for i in list.size():
		if is_same(list[i], entry):
			list.remove_at(i)
			return


## The cells a box lies in, or none when it lies in more than `MOST_CELLS`.
static func _cells_of(box: AABB) -> Array[Vector3i]:
	var out: Array[Vector3i] = []
	var from := (box.position / CELL).floor()
	var to := (box.end / CELL).floor()
	var span := to - from + Vector3.ONE
	if span.x * span.y * span.z > MOST_CELLS:
		return out
	for x in range(int(from.x), int(to.x) + 1):
		for y in range(int(from.y), int(to.y) + 1):
			for z in range(int(from.z), int(to.z) + 1):
				out.append(Vector3i(x, y, z))
	return out


## The other walls in the graph whose boxes meet this one's, in the order they were added.
func _near(entry: Dictionary) -> Array[Dictionary]:
	var box: AABB = entry["box"]
	var found: Dictionary[int, Dictionary] = {}
	var cells := _cells_of(box)
	var lists: Array = [_wide]
	if cells.is_empty():
		lists.append_array(_cells.values())
	for cell in cells:
		if _cells.has(cell):
			lists.append(_cells[cell])
	for list: Array in lists:
		for other: Dictionary in list:
			if box.intersects(other["box"] as AABB):
				found[int(other["number"])] = other
	found.erase(int(entry["number"]))
	var numbers := found.keys()
	numbers.sort()
	var out: Array[Dictionary] = []
	for number: int in numbers:
		out.append(found[number])
	return out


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
	entry["global"] = body.global_transform
	if not body.needs_support:
		for i in count:
			_graph.set_ground(base + i)
	else:
		for i in body.anchored_pieces(block["skins"]):
			_graph.set_ground(base + i)
		var own: Array[RID] = []
		for piece in body.live_chunks():
			own.append(piece.get_rid())
		var sides := _ground_sides(entry, own)
		if not sides.is_empty():
			for i in count:
				if body.is_piece_held(i) and _piece_on_ground(entry, block["skins"][i], sides, own):
					_graph.set_ground(base + i)
	_join(entry)
	for i in count:
		if not body.is_piece_held(i):
			_graph.kill(base + i)


## Links a wall to every wall in the graph whose side lies against one of its own.
func _join(entry: Dictionary) -> void:
	var joints: Array = []
	var up := global_basis.orthonormalized().inverse() * Vector3.UP
	for against in _near(entry):
		if int(against["count"]) == 0:
			continue
		var strength := minf(entry["strength"], against["strength"])
		for pair: Array in SupportGraph.flat_sides(entry["sides"], against["sides"], joint_gap):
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


## True when anything static lies against a whole wall. One look at all of its surroundings is enough for most walls.
func _touches_ground(entry: Dictionary) -> bool:
	var around: Vector3 = entry["size"] + Vector3.ONE * 2.0 * (joint_gap + 0.05)
	if _ground_in(entry, Vector3.ZERO, around, [], 32) == Ground.NO:
		return false
	for side: int in [5, 4, 3, 2, 1, 0]:  # most stand on something
		if _on_ground(entry, entry["skins"][0][side], []):
			return true
	return false


## Sides of the wall with something static against them.
func _ground_sides(entry: Dictionary, own: Array[RID]) -> PackedInt32Array:
	var out := PackedInt32Array()
	for skin: Array in SupportGraph.box_skins(entry["size"]):
		if _on_ground(entry, skin, own):
			out.append(int(skin[0]))
	return out


func _piece_on_ground(entry: Dictionary, skins: Array, sides: PackedInt32Array, own: Array[RID]) -> bool:
	for skin: Array in skins:
		if sides.has(int(skin[0])) and _on_ground(entry, skin, own):
			return true
	return false


## True when static ground lies within `joint_gap` outside a skin, or up to 0.25 m inside it: walls are often sunk in.
func _on_ground(entry: Dictionary, skin: Array, own: Array[RID]) -> bool:
	var side := int(skin[0])
	var normal := SupportGraph.side_normal(side)
	var box := AABB((skin[1] as PackedVector3Array)[0], Vector3.ZERO)
	for p in skin[1] as PackedVector3Array:
		box = box.expand(p)
	var inward := minf(0.25, SupportGraph.side_reach(side, entry["size"]))
	# Pulled in at the edges, so the floor does not count as touching the front of a wall that stands on it.
	var across := Vector3.ONE - normal.abs()
	box.size = (box.size - across * 0.04).max(across * 0.01)
	box.position += across * 0.02
	var middle := box.get_center() + normal * (joint_gap - inward) * 0.5
	var full := box.size + normal.abs() * (inward + joint_gap)
	return _ground_in(entry, middle, full, own, 16) == Ground.YES


## Looks for static ground in a box in the wall's own space. UNSURE: there is more in it than the `most` looked at.
func _ground_in(entry: Dictionary, middle: Vector3, full: Vector3, own: Array[RID], most: int) -> Ground:
	var shape := BoxShape3D.new()
	shape.size = full
	var query := PhysicsShapeQueryParameters3D.new()
	query.shape = shape
	query.transform = (entry["global"] as Transform3D) * Transform3D(Basis.IDENTITY, middle)
	query.collision_mask = entry["mask"]
	query.exclude = own
	var hits := get_world_3d().direct_space_state.intersect_shape(query, most)
	for hit in hits:
		if _is_ground(hit["collider"] as Node, int(entry["body"])):
			return Ground.YES
	return Ground.UNSURE if hits.size() == most else Ground.NO


func _is_ground(node: Node, wall: int) -> bool:
	if node == null or node is CharacterBody3D or node.has_method(&"surface_at"):
		return false
	var parent := node.get_parent()
	if parent == null or parent.has_method(&"surface_at"):
		return false  # a rubble heap at the wall's foot
	if parent is AaaFractureBody:
		# Walls of this structure are joined in the graph. Walls outside it hold like ground while they stand.
		return parent.get_instance_id() != wall and not _entries.has(parent as AaaFractureBody) \
				and not (_solo == null and is_ancestor_of(parent)) \
				and (not node is RigidBody3D or bool(node.get_meta(&"aaa_held", false)))
	return not node is RigidBody3D
