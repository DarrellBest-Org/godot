extends SceneTree
## Lays loose wire headless on a heap, on a bare floor and hanging, and prints what it measures as one line:
##
##     godot --headless --path game --script res://addons/aaa_rubble/wire_check.gd -- 7
##
## Argument: seed (default 1).

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const LooseWire := preload("res://addons/aaa_rubble/loose_wire.gd")
const HeapTop := preload("res://addons/aaa_rubble/heap_top.gd")

const LIMITS := Rect2(-1.8, -1.2, 3.6, 2.4)
## A strand this far (meters) above what is under it is not touching it.
const TOUCHING := 0.004
## On a heap it bridges the hollows between the pieces: this deep counts as lying on it.
const HOLLOW := 0.02
## Where the wire stands when it is laid on a bank: moved and turned, so soil heights are read in the world.
const BANK_PLACE := Transform3D(Basis(Vector3(0, 0, -1), Vector3.UP, Vector3(1, 0, 0)), Vector3(4.0, -1.8, 2.0))


## Soil in the world's space, as drift_bank.gd gives it: 10 cm deep under the wire's middle and sloping.
class Bank extends Node3D:
	func height_at_global(at: Vector3) -> float:
		return BANK_PLACE.origin.y + 0.1 + 0.05 * (at.x - BANK_PLACE.origin.x)


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var chosen := int(args[0]) if args.size() > 0 else 1
	var out := {}
	var scene := Node3D.new()
	var pile := RubbleField.new()
	pile.name = "Heap"
	pile.fragment_count = 12000
	pile.footprint = Vector2(3.0, 2.2)
	pile.peak_height = 0.5
	pile.size_max = 0.25
	scene.add_child(pile)
	pile.generate()
	var wire := LooseWire.new()
	scene.add_child(wire)
	wire.seed = chosen
	wire.footprint = Vector2(3.0, 2.0)
	wire.bounds = LIMITS
	wire.heap = ^"../Heap"
	out["heap"] = _measured(wire, pile)
	wire.heap = NodePath()
	out["floor"] = _measured(wire, null)
	var first := _points(wire)
	wire.generate()
	out["repeats"] = _points(wire) == first
	wire.seed = chosen + 1
	wire.generate()
	out["seed_matters"] = _points(wire) != first
	out["bank_gaps"] = _bank_gaps(scene, wire)
	wire.cable_count = 0
	wire.tangle_count = 0
	wire.conduit_count = 0
	wire.generate()
	out["nodes_when_empty"] = wire.get_child_count()
	wire.hang_from = PackedVector3Array([Vector3(0.0, 2.5, 0.0), Vector3(-0.8, 2.5, 0.2)])
	wire.hang_length = Vector2(3.4, 3.8)
	wire.spans = PackedVector3Array([Vector3(-1.5, 2.4, -0.8), Vector3(1.5, 2.2, -0.8)])
	out["hanging"] = _measured(wire, null)
	out["hanging_ends"] = []
	for strand in wire.strands():
		var path: PackedVector3Array = strand["points"]
		(out["hanging_ends"] as Array).append([path[0].y, path[-1].y, path[0].distance_to(path[-1])])
	wire.spans = PackedVector3Array()
	wire.hang_length = Vector2(1.5, 1.8)
	wire.generate()
	var lowest := INF
	for point in _points(wire):
		lowest = minf(lowest, point.y)
	out["dangling_lowest"] = lowest
	print("BUILD WIRE %s" % JSON.stringify(out))
	scene.free()
	quit(0)


## The lowest a strand's underside lies over the soil, and the middle one of all of them (meters).
func _bank_gaps(scene: Node3D, wire: LooseWire) -> Array:
	var bank := Bank.new()
	bank.name = "Bank"
	scene.add_child(bank)
	wire.transform = BANK_PLACE
	wire.soil = ^"../Bank"
	wire.generate()
	var gaps := PackedFloat32Array()
	for strand in wire.strands():
		for point: Vector3 in strand["points"]:
			var world := wire.transform * point
			gaps.append(world.y - (strand["radius"] as float) - bank.height_at_global(world))
	gaps.sort()
	wire.soil = NodePath()
	wire.transform = Transform3D.IDENTITY
	return [gaps[0], gaps[gaps.size() / 2]]


func _points(wire: Node3D) -> PackedVector3Array:
	return (wire.get_node(^"Strands") as MeshInstance3D).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]


## Generates the wire and measures it: stats, how far it strays, how deep it sinks, the longest stretch of a lying cable
## that touches nothing, and at every crossing the gap between the two strands (below 0: one is in the other).
func _measured(wire: LooseWire, pile: Node) -> Dictionary:
	var out := wire.generate().duplicate()
	out["draws"] = wire.get_child_count()
	var arrays := (wire.get_node(^"Strands") as MeshInstance3D).mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var flipped := 0
	for i in range(0, indices.size(), 3):
		var a := points[indices[i]]
		var outward := (points[indices[i + 2]] - a).cross(points[indices[i + 1]] - a)
		var normal := normals[indices[i]] + normals[indices[i + 1]] + normals[indices[i + 2]]
		flipped += 1 if outward.length() > 1e-10 and outward.dot(normal) < 0.0 else 0
	out["flipped"] = flipped
	var outside := 0.0
	var lowest := INF
	for point in points:
		outside = maxf(outside, maxf(maxf(LIMITS.position.x - point.x, point.x - LIMITS.end.x),
				maxf(LIMITS.position.y - point.z, point.z - LIMITS.end.y)))
		lowest = minf(lowest, point.y)
	out["outside"] = outside
	out["lowest"] = lowest
	var top := HeapTop.new()
	top.read(pile)
	var worst := INF
	var crossings := 0
	var longest := 0.0
	var tallest := 0.0
	var strands := wire.strands()
	for i in strands.size():
		var path: PackedVector3Array = strands[i]["points"]
		var radius: float = strands[i]["radius"]
		var free := 0.0
		for k in path.size() - 1:
			var touches := false
			for j in i + 1:
				var other: PackedVector3Array = strands[j]["points"]
				var both: float = radius + (strands[j]["radius"] as float)
				for m in other.size() - 1:
					if j == i and absi(m - k) * 2 < ceili(16.0 * radius / maxf(path[k].distance_to(path[k + 1]), 0.001)) + 4:
						continue
					if maxf(path[k].x, path[k + 1].x) + 0.05 < minf(other[m].x, other[m + 1].x) \
							or minf(path[k].x, path[k + 1].x) - 0.05 > maxf(other[m].x, other[m + 1].x):
						continue
					var near := Geometry3D.get_closest_points_between_segments(path[k], path[k + 1], other[m], other[m + 1])
					var gap := near[0].distance_to(near[1]) - both
					touches = touches or gap < TOUCHING
					if near[0].y < top.at(near[0].x, near[0].z):  # the root of a cable, inside the heap
						continue
					if gap < 0.0 and gap / both < worst:
						worst = gap / both
					crossings += 1 if gap < TOUCHING else 0
			var middle := (path[k] + path[k + 1]) * 0.5
			var under := middle.y - radius
			var side := (path[k + 1] - path[k]).cross(Vector3.UP).normalized() * radius
			under -= maxf(top.at(middle.x, middle.z), maxf(top.at(middle.x + side.x, middle.z + side.z), top.at(middle.x - side.x, middle.z - side.z)))
			tallest = maxf(tallest, under)
			free = 0.0 if touches or under < (TOUCHING if pile == null else HOLLOW) else free + path[k].distance_to(path[k + 1])
			if strands[i]["kind"] == 0:
				longest = maxf(longest, free)
	out["crossing_contacts"] = crossings
	out["deepest_overlap"] = 0.0 if worst == INF else -worst  # as a share of the two radii
	out["longest_free"] = longest
	out["highest_above_ground"] = tallest
	return out
