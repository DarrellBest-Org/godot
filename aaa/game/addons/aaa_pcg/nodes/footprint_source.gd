class_name AaaPcgFootprintSource
extends "res://addons/aaa_pcg/pcg_node.gd"
## Places points round building footprints: every `spacing` metres along the walls, in the corners that stick out or go
## in, or on both sides of each entrance. They stand `offset` metres outside the wall and face away from it (local -Z).
## A point inside another footprint or nearer than that to any wall is left out, and so are corners where another
## footprint touches: nothing lands where two buildings meet or in a gap too narrow for it. Walls that bend by less than
## `LEAST_TURN_DEG` count as one, so a round tower has a row all the way round.
##
## Ids follow the index of the footprint, the edge and the entrance, so cell splitting is exact, but one added in the
## middle of a list shifts those after it. A courtyard needs an outline that goes in through a slit: a ring of its own is
## a building. An outline must not cross itself; that is not checked.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")

enum Part { WALLS, OUTER_CORNERS, INNER_CORNERS, ENTRANCES }

## A vertex where the wall turns less than this is not a corner. (Just under 15, for a 24-sided tower.)
const LEAST_TURN_DEG := 14.99
## In a sharp corner the point goes no farther from the vertex than this many offsets.
const LONGEST_MITRE := 4.0
## Share of `offset` that must be free: in a bend too gentle to be a corner the next wall is a little nearer.
const FREE_SHARE := 0.96
## A corner this near to another footprint, metres, touches it.
const TOUCHING := 0.01

@export var part := Part.WALLS
## Building outlines in world (x, z) metres, in either direction, the first vertex not repeated at the end.
@export var footprints: Array[PackedVector2Array] = []
## Each as (footprint index, edge index, metres from the edge's first vertex to the middle of the opening). Edge 0 goes
## from vertex 0 to vertex 1.
@export var entrances := PackedVector3Array()
## Distance from the wall, metres (must be > 0).
@export var offset := 0.5
## WALLS: distance between points, metres (must be > 0); the row is centred on its wall.
@export var spacing := 4.0
## WALLS: metres kept clear at both ends of each wall, that is, at its corners.
@export var corner_clear := 1.0
## WALLS: metres kept clear to each side of an entrance's middle. ENTRANCES: how far from it the two points stand; one
## that would be past the end of the wall, or in front of another entrance, is left out.
@export var entrance_clear := 1.5
## Priority passed downstream to self-pruning (higher wins).
@export var priority := 0.0
## Optional initial footprint radius in metres.
@export var radius := 0.0


func validate_params() -> Array[String]:
	var errs: Array[String] = []
	if offset <= 0.0 or spacing <= 0.0 or corner_clear < 0.0 or entrance_clear < 0.0:
		errs.append("Node '%s': offset and spacing must be > 0 m, corner_clear and entrance_clear >= 0 m." % node_name)
	for f in footprints.size():
		var outline := footprints[f]
		if outline.size() < 3:
			errs.append("Node '%s': footprints[%d] has fewer than 3 vertices." % [node_name, f])
		for e in outline.size():
			if outline[e].distance_squared_to(outline[(e + 1) % outline.size()]) < 1e-6:
				errs.append("Node '%s': footprints[%d] repeats vertex %d." % [node_name, f, e])
	for i in entrances.size():
		var at := entrances[i]
		var f := int(at.x)
		var e := int(at.y)
		var known := f == at.x and e == at.y and f >= 0 and f < footprints.size() and e >= 0 and e < footprints[f].size()
		var length := footprints[f][e].distance_to(footprints[f][(e + 1) % footprints[f].size()]) if known else 0.0
		if not known or not (at.z >= 0.0 and at.z <= length):  # so written, NAN fails too
			errs.append("Node '%s': entrances[%d] %s is not on a wall." % [node_name, i, at])
	return errs


func max_point_radius(_upstream_max: float) -> float:
	return maxf(radius, 0.0)


func evaluate(region: Rect2, ctx: Dictionary, _eval_input: Callable) -> PcgPoints:
	var out := PcgPoints.new()
	if region.size.x <= 0.0 or region.size.y <= 0.0:
		return out
	var close := {}  # index of each footprint that has points here or keeps others out -> its box, `offset` larger
	var near := region.grow(offset * LONGEST_MITRE + 0.01)
	for f in footprints.size():
		var box := Rect2(footprints[f][0], Vector2.ZERO)
		for vertex in footprints[f]:
			box = box.expand(vertex)
		if near.intersects(box, true):
			close[f] = box.grow(offset)
	var doors := {}  # footprint -> where its entrances are
	for at in entrances:
		var f := int(at.x)
		if close.has(f):
			var a := footprints[f][int(at.y)]
			var b := footprints[f][(int(at.y) + 1) % footprints[f].size()]
			var there: PackedVector2Array = doors.get(f, PackedVector2Array())
			there.append(a + (b - a).normalized() * at.z)
			doors[f] = there
	for f: int in close:
		var reach: Rect2 = close[f].grow(offset * LONGEST_MITRE)
		var beside := {}  # of `close`, those that a point of this one can be near, itself included
		for other: int in close:
			if reach.intersects(close[other]):
				beside[other] = close[other]
		var spots: Array[Array] = []  # [on the wall, unit vector to the outside, metres outside, index]
		match part:
			Part.WALLS:
				spots = _wall_spots(footprints[f])
			Part.ENTRANCES:
				spots = _entrance_spots(f)
			_:
				spots = _corner_spots(f, beside)
		var openings: PackedVector2Array = doors.get(f, PackedVector2Array())
		for spot in spots:
			var on_wall: Vector2 = spot[0]
			var facing: Vector2 = spot[1]
			var at := on_wall + facing * float(spot[2])
			if not region.has_point(at):
				continue
			if part == Part.WALLS or part == Part.ENTRANCES:
				if Array(openings).any(func(door: Vector2) -> bool: return door.distance_to(on_wall) < entrance_clear - 0.01):
					continue
			if beside.keys().any(func(other: int) -> bool:
					return beside[other].has_point(at) and _reaches(at, footprints[other], offset * FREE_SHARE)):
				continue
			var g := (ctx["ground"] as PcgGround).sample_vec4(at.x, at.y)
			if is_nan(g.w):
				continue
			var id := PcgHash.point_id(PcgHash.hash_name(node_name), spot[3].x, spot[3].y, f)
			out.append_point(id, Vector3(at.x, g.w, at.y), Vector3(g.x, g.y, g.z), atan2(-facing.x, -facing.y), 0.0,
				Vector3.ONE, priority, radius)
	return out


## How far the wall turns at the start of edge `e`, radians: more than 0 where the building sticks out.
static func _bend(outline: PackedVector2Array, e: int) -> float:
	var count := outline.size()
	var before := outline[e] - outline[(e + count - 1) % count]
	return before.angle_to(outline[(e + 1) % count] - outline[e]) * _turn(outline)


static func _turn(outline: PackedVector2Array) -> float:
	return -1.0 if Geometry2D.is_polygon_clockwise(outline) else 1.0


static func _outward(outline: PackedVector2Array, e: int, turn: float) -> Vector2:
	var along := (outline[(e + 1) % outline.size()] - outline[e]).normalized()
	return Vector2(along.y, -along.x) * turn


func _wall_spots(outline: PackedVector2Array) -> Array[Array]:
	var spots: Array[Array] = []
	var count := outline.size()
	var turn := _turn(outline)
	var starts: Array[int] = []
	for e in count:
		if absf(_bend(outline, e)) >= deg_to_rad(LEAST_TURN_DEG):
			starts.append(e)
	var round_it := starts.is_empty()  # no corner at all: a ring
	if round_it:
		starts.append(0)
	for c in starts.size():
		var first := starts[c]
		var edges := posmod(starts[(c + 1) % starts.size()] - first - 1, count) + 1
		var length := 0.0
		for n in edges:
			length += outline[(first + n) % count].distance_to(outline[(first + n + 1) % count])
		var room := length if round_it else length - 2.0 * corner_clear
		if room < 0.0:
			continue
		var last := floori(room / spacing + 1e-6) - (1 if round_it else 0)
		var n := 0
		var passed := 0.0  # metres of the wall before edge `first + n`
		for k in last + 1:
			var s := length * 0.5 + (k - last * 0.5) * spacing
			var e := (first + n) % count
			var here := outline[e].distance_to(outline[(e + 1) % count])
			while s > passed + here and n < edges - 1:
				passed += here
				n += 1
				e = (first + n) % count
				here = outline[e].distance_to(outline[(e + 1) % count])
			var along := (outline[(e + 1) % count] - outline[e]) / here
			spots.append([outline[e] + along * (s - passed), _outward(outline, e, turn), offset, Vector2i(k, first)])
	return spots


func _entrance_spots(f: int) -> Array[Array]:
	var spots: Array[Array] = []
	var outline := footprints[f]
	var turn := _turn(outline)
	for i in entrances.size():
		if int(entrances[i].x) != f:
			continue
		var e := int(entrances[i].y)
		var edge := outline[(e + 1) % outline.size()] - outline[e]
		for side in 2:
			var s := entrances[i].z + (entrance_clear if side == 1 else -entrance_clear)
			if s >= 0.0 and s <= edge.length():
				spots.append([outline[e] + edge.normalized() * s, _outward(outline, e, turn), offset, Vector2i(i, side)])
	return spots


func _corner_spots(f: int, beside: Dictionary) -> Array[Array]:
	var spots: Array[Array] = []
	var outline := footprints[f]
	var count := outline.size()
	var turn := _turn(outline)
	for e in count:
		var bend := _bend(outline, e)
		if absf(bend) < deg_to_rad(LEAST_TURN_DEG) or (bend < 0.0) != (part == Part.INNER_CORNERS):
			continue
		if beside.keys().any(func(other: int) -> bool:
				return other != f and beside[other].has_point(outline[e]) and _reaches(outline[e], footprints[other], TOUCHING)):
			continue
		var outward := _outward(outline, e, turn)
		var facing := (_outward(outline, (e + count - 1) % count, turn) + outward).normalized()
		var reach := offset / maxf(facing.dot(outward), 1e-6)
		if reach > offset * LONGEST_MITRE:
			if part == Part.INNER_CORNERS:
				continue  # too tight to stand in
			reach = offset * LONGEST_MITRE
		spots.append([outline[e], facing, reach, Vector2i(0, e)])
	return spots


## Whether `at` is inside the outline or nearer than `metres` to it. In 64 bits: Geometry2D's own test, in 32, goes wrong
## tens of kilometres out.
static func _reaches(at: Vector2, outline: PackedVector2Array, metres: float) -> bool:
	var inside := false
	for e in outline.size():
		var a := outline[e]
		var b := outline[(e + 1) % outline.size()]
		var ax := float(a.x) - at.x
		var az := float(a.y) - at.y
		var dx := float(b.x) - a.x
		var dz := float(b.y) - a.y
		var t := clampf(-(ax * dx + az * dz) / (dx * dx + dz * dz), 0.0, 1.0)
		var nx := ax + dx * t
		var nz := az + dz * t
		if nx * nx + nz * nz < metres * metres:
			return true
		if (az > 0.0) != (az + dz > 0.0) and ax - az * dx / dz > 0.0:
			inside = not inside
	return inside
