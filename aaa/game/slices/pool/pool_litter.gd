extends RefCounted
## What people and the building left lying in the pool besides rubble: paper, card and bags (addons/aaa_litter) and torn
## cable (addons/aaa_rubble/loose_wire.gd). Built by build_pool.gd, after the soil they lie on.

const LitterField := preload("res://addons/aaa_litter/litter_field.gd")
const LooseWire := preload("res://addons/aaa_rubble/loose_wire.gd")
## The pool basin's half size and depth, and the strip of coping round it (build_pool.gd).
const BASIN := Vector2(8.0, 3.0)
const DEPTH := 1.8
const COPING := 0.35
## Half the floor kept clear round each piece of set dressing (meters).
const CLEAR := 0.3
const COUNTS: Array[StringName] = [&"sheet_count", &"scrap_count", &"newspaper_count", &"card_count", &"box_count", &"bag_count"]
## Name, the soil it lies on (whose place it shares), size, seed, how much it gathers in drifts, then COUNTS.
const FLOORS := [
	["PaperBasin", "DriftBasin", Vector2(15.6, 5.6), 95, 0.35, 60, 260, 8, 14, 2, 4],
	["PaperDeck", "DriftDeck", Vector2(23.4, 11.4), 62, 0.5, 110, 380, 18, 20, 2, 3],
]
## Heap the cable comes out of, its soil, seed, cables, tangles, conduits, and how far it may reach in the heap's space.
const WIRES := [
	["RubbleDeck", "DriftDeck", 91, 5, 2, 1, Rect2(-4.6, -1.2, 9.2, 2.5)],
	["RubbleBasin", "DriftBasin", 92, 7, 3, 1, Rect2(-4.9, -0.9, 9.8, 3.1)],
	["Bank1", "DriftBasin", 93, 5, 2, 1, Rect2(-3.4, -0.6, 6.8, 2.1)],
]


## `add` puts a node under a parent and gives it its owner; `dressing` is build_pool.gd's list of set dressing.
static func build(props: Node3D, add: Callable, wetness: float, dressing: Array) -> void:
	for entry: Array in WIRES:
		var heap := props.get_node(NodePath(entry[0])) as Node3D
		var wire := LooseWire.new()
		wire.name = "Wire" + String(entry[0])
		wire.transform = heap.transform
		wire.heap = NodePath("../" + String(entry[0]))
		wire.soil = NodePath("../" + String(entry[1]))
		wire.footprint = heap.get(&"footprint")
		wire.seed = entry[2]
		wire.cable_count = entry[3]
		wire.cable_diameter = Vector2(0.007, 0.014)  # mains and lighting cable of a public building
		wire.jacket_shares = PackedFloat32Array([0.35, 0.35, 0.3])
		wire.tangle_count = entry[4]
		wire.conduit_count = entry[5]
		wire.bounds = entry[6]
		wire.wetness = wetness
		wire.shadows = false
		add.call(props, wire)
	for entry: Array in FLOORS:
		var soil := props.get_node(NodePath(entry[1])) as Node3D
		var field := LitterField.new()
		field.name = entry[0]
		field.transform = soil.transform
		field.ground = NodePath("../" + String(entry[1]))
		field.area = entry[2]
		field.seed = entry[3]
		field.clustering = entry[4]
		for i in COUNTS.size():
			field.set(COUNTS[i], entry[5 + i])
		field.wetness = wetness
		field.flat_shadows = false  # eight lights cast shadows here
		field.exclude = _taken(props, soil.position, dressing)
		if soil.position.y > -0.5 * DEPTH:  # the deck runs round the basin
			var hole := Vector3(BASIN.x + COPING, 1.0, BASIN.y + COPING)
			field.exclude.append(AABB(-hole, 2.0 * hole))
		add.call(props, field)


## The heaps and the set dressing standing on the floor at `floor_at`, as boxes in that floor's space.
static func _taken(props: Node3D, floor_at: Vector3, dressing: Array) -> Array[AABB]:
	var boxes: Array[AABB] = []
	for node: Node3D in props.get_children():
		var heap := String(node.name).begins_with("Rubble") or String(node.name).begins_with("Bank")
		if heap and is_equal_approx(node.position.y, floor_at.y):
			var size: Vector2 = node.get(&"footprint")
			var place := node.transform
			place.origin -= floor_at
			boxes.append(place * AABB(Vector3(-size.x, -1.0, -size.y) * 0.4, Vector3(size.x, 2.0, size.y) * 0.8))
	for entry: Array in dressing:
		var at: Vector3 = entry[1] - floor_at
		if absf(at.y) < 0.1:
			boxes.append(AABB(at - Vector3(CLEAR, 1.0, CLEAR), Vector3(CLEAR, 1.0, CLEAR) * 2.0))
	return boxes
