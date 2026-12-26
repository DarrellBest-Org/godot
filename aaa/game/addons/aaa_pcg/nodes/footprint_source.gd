class_name AaaPcgFootprintSource
extends "res://addons/aaa_pcg/pcg_node.gd"
## Places points round building footprints: every `spacing` metres along the walls, in the corners that stick out or go
## in, or on both sides of each entrance. All stand `offset` metres outside the wall and face away from it (local -Z).
## A point inside another footprint is left out, so nothing lands where two buildings touch. Ids are anchored to the
## footprint's and the edge's index, so cell splitting is exact.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")

enum Part { WALLS, OUTER_CORNERS, INNER_CORNERS, ENTRANCES }

## A vertex where the wall turns less than this is not a corner.
const LEAST_TURN_DEG := 15.0
## In a sharp corner the point goes no farther from the vertex than this many offsets.
const LONGEST_MITRE := 4.0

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
## WALLS: metres kept clear at both ends of each wall.
@export var corner_clear := 1.0
## WALLS: metres kept clear to each side of an entrance's middle. ENTRANCES: how far from it the two points stand.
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
		var known := f >= 0 and f < footprints.size() and e >= 0 and e < footprints[f].size()
		if not known or at.z < 0.0 or at.z > footprints[f][e].distance_to(footprints[f][(e + 1) % footprints[f].size()]):
			errs.append("Node '%s': entrances[%d] %s is not on a wall." % [node_name, i, at])
	return errs


func max_point_radius(_upstream_max: float) -> float:
	return maxf(radius, 0.0)


func evaluate(region: Rect2, ctx: Dictionary, _eval_input: Callable) -> PcgPoints:
	var out := PcgPoints.new()
	if region.size.x <= 0.0 or region.size.y <= 0.0:
		return out
	var boxes: Array[Rect2] = []
	for outline in footprints:
		var box := Rect2(outline[0], Vector2.ZERO)
		for vertex in outline:
			box = box.expand(vertex)
		boxes.append(box)
	var openings := {}  # Vector2i(footprint, edge) -> the metres along it
	for at in entrances:
		var key := Vector2i(int(at.x), int(at.y))
		openings[key] = openings.get(key, []) + [at.z]
	var near := region.grow(offset * LONGEST_MITRE + 0.01)
	for f in footprints.size():
		if not near.intersects(boxes[f], true):
			continue
		var outline := footprints[f]
		var count := outline.size()
		var turn := -1.0 if Geometry2D.is_polygon_clockwise(outline) else 1.0
		for e in count:
			var a := outline[e]
			var b := outline[(e + 1) % count]
			var along := (b - a).normalized()
			var outward := Vector2(along.y, -along.x) * turn
			var doors: Array = openings.get(Vector2i(f, e), [])
			match part:
				Part.WALLS:
					var length := a.distance_to(b)
					var room := length - 2.0 * corner_clear
					var last := floori(room / spacing + 1e-6) if room >= 0.0 else -1
					for k in last + 1:
						var s := length * 0.5 + (k - last * 0.5) * spacing
						if not doors.any(func(door: float) -> bool: return absf(s - door) < entrance_clear):
							_emit(a + along * s + outward * offset, outward, Vector3i(k, e, f), region, boxes, ctx, out)
				Part.ENTRANCES:
					for d in doors.size():
						for side in 2:
							var s: float = doors[d] + (entrance_clear if side == 1 else -entrance_clear)
							_emit(a + along * s + outward * offset, outward, Vector3i(d * 2 + side, e, f), region, boxes, ctx, out)
				_:
					var before := (a - outline[(e + count - 1) % count]).normalized()
					var bend := before.angle_to(along) * turn
					if absf(bend) < deg_to_rad(LEAST_TURN_DEG) or (bend < 0.0) != (part == Part.INNER_CORNERS):
						continue
					var facing := (Vector2(before.y, -before.x) * turn + outward).normalized()
					var reach := offset / maxf(facing.dot(outward), 1e-6)
					if reach > offset * LONGEST_MITRE:
						if part == Part.INNER_CORNERS:
							continue  # too tight to stand in
						reach = offset * LONGEST_MITRE
					_emit(a + facing * reach, facing, Vector3i(0, e, f), region, boxes, ctx, out)
	return out


func _emit(at: Vector2, facing: Vector2, index: Vector3i, region: Rect2, boxes: Array[Rect2], ctx: Dictionary,
		out: PcgPoints) -> void:
	if not region.has_point(at):
		return
	for f in footprints.size():
		if boxes[f].has_point(at) and Geometry2D.is_point_in_polygon(at, footprints[f]):
			return
	var g := (ctx["ground"] as PcgGround).sample_vec4(at.x, at.y)
	if is_nan(g.w):
		return
	var id := PcgHash.point_id(PcgHash.hash_name(node_name), index.x, index.y, index.z)
	out.append_point(id, Vector3(at.x, g.w, at.y), Vector3(g.x, g.y, g.z), atan2(-facing.x, -facing.y), 0.0,
		Vector3.ONE, priority, radius)
