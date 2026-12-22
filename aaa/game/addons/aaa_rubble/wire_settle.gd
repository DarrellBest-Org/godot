extends RefCounted
## Lays strands (cable, wire, conduit) down one after another for loose_wire.gd: each follows the ground, climbs over the
## strands already there and over its own earlier turns, and comes down again over the distance its stiffness allows.

const HeapTop := preload("res://addons/aaa_rubble/heap_top.gd")
## Side of the grid cells strands are looked up in (meters). Two strands touch well within one cell of each other.
const CELL := 0.035
## A strand higher than this over the ground is hanging, not lying: others pass under it instead of over it.
const HANGING := 0.3
const PASSES := 8
## Meters over which a strand comes up out of a heap. Its root stays where it is dug in, so it cannot climb over others.
const ROOT := 0.16
## On a heap a strand has slid down into the hollows: it bridges this much less than its stiffness would let it.
const SLACK_ON_HEAP := 0.5

var top: HeapTop
## Every strand settled so far: {points, radius, kind}, ends included, as drawn.
var strands: Array[Dictionary] = []
## The most a strand was lifted over others in the last `settle` (meters). INF: its root is in the way of others.
var highest_lift := 0.0

var _points := PackedVector3Array()  # both ends of each lying segment, over all strands
var _radii := PackedFloat32Array()  # one per segment
var _grid: Dictionary[Vector2i, PackedInt32Array] = {}


## Heights for a strand of this radius whose line on the plan is `plan` (points `step` apart). `raise` is what it wants to
## stand above lying flat, per point (negative: dug in). `reach` is how far from a 1 cm step up it lies flat again.
## `held`: heights of its middle where it hangs instead of lying, -INF where it lies (empty: it lies all along).
func settle(plan: PackedVector2Array, radius: float, step: float, raise: PackedFloat32Array, reach: float,
		held := PackedFloat32Array()) -> PackedVector3Array:
	var count := plan.size()
	var needed := PackedFloat32Array()
	needed.resize(count)
	for i in count:
		var along := (plan[mini(i + 1, count - 1)] - plan[maxi(i - 1, 0)]).normalized()
		var side := Vector2(-along.y, along.x) * radius
		var at := plan[i]
		needed[i] = radius + maxf(top.at(at.x, at.y), maxf(top.at(at.x + side.x, at.y + side.y), top.at(at.x - side.x, at.y - side.y)))
	# The strand's own line runs under every peak of the ground and is lifted over them, so it bridges what is too narrow
	# for it to sink into and never bends sharper than it can.
	var base := _under(needed, ceili(0.05 / step)) if top.uneven() else needed.duplicate()
	var blocked := false
	for i in count:
		base[i] = maxf(base[i] + raise[i], held[i] if i < held.size() else -INF)
		var others := _over_others(plan[i], radius, step)
		blocked = blocked or (raise[0] < 0.0 and i * step < ROOT and others > -INF)
		needed[i] = maxf(needed[i] + minf(raise[i], 0.0), others)
	if top.uneven():
		reach *= SLACK_ON_HEAP
	var pairs := _own_crossings(plan, radius, step)
	var heights := base.duplicate()
	for turn in PASSES:
		var lifts := PackedFloat32Array()
		lifts.resize(count)
		for i in count:
			lifts[i] = needed[i] - base[i]
		for pair in pairs:  # over (x) lies on under (y), with z between their middles
			var over := int(pair.x)
			lifts[over] = maxf(lifts[over], heights[int(pair.y)] + pair.z - base[over])
		var eased := _rounded(_ease(lifts, step, reach), 4 if top.uneven() else 2)
		var moved := 0.0
		for i in count:
			if raise[0] < 0.0 and i * step < ROOT:  # its root stays in the heap
				eased[i] *= smoothstep(0.0, ROOT, i * step)
			moved = maxf(moved, absf(base[i] + eased[i] - heights[i]))
			heights[i] = base[i] + eased[i]
		if moved < 0.0001:
			break
	highest_lift = INF if blocked else 0.0
	var path := PackedVector3Array()
	for i in count:
		highest_lift = maxf(highest_lift, heights[i] - base[i])
		path.append(Vector3(plan[i].x, heights[i], plan[i].y))
	return path


## How much a line on the plan climbs and falls (meters): the lower, the more likely a cable slid to lie along it.
func climb(plan: PackedVector2Array) -> float:
	var total := 0.0
	for i in range(4, plan.size(), 4):
		total += absf(top.at(plan[i].x, plan[i].y) - top.at(plan[i - 4].x, plan[i - 4].y))
	return total


## Puts a settled strand down, so that the next ones go over it.
func lay(path: PackedVector3Array, radius: float, kind: int) -> void:
	strands.append({"points": path, "radius": radius, "kind": kind})
	for i in path.size() - 1:
		var middle := (path[i] + path[i + 1]) * 0.5
		if middle.y - radius - top.at(middle.x, middle.z) > HANGING:
			continue
		var cell := _cell(Vector2(middle.x, middle.z))
		if not _grid.has(cell):
			_grid[cell] = PackedInt32Array()
		_grid[cell].append(_radii.size())
		_radii.append(radius)
		_points.append(path[i])
		_points.append(path[i + 1])


## The path with the points that a straight piece can stand for left out (`tolerance` meters off it at most).
static func thinned(path: PackedVector3Array, tolerance: float) -> PackedVector3Array:
	var kept := PackedVector3Array([path[0]])
	var from := 0
	while from < path.size() - 1:
		var to := from + 1
		while to + 1 < path.size() and to - from < 24 and _straight(path, from, to + 1, tolerance):
			to += 1
		kept.append(path[to])
		from = to
	return kept


static func _straight(path: PackedVector3Array, from: int, to: int, tolerance: float) -> bool:
	var chord := path[to] - path[from]
	var length := chord.length()
	if length < 1e-6:
		return false
	chord /= length
	for i in range(from + 1, to):
		var off := path[i] - path[from]
		if (off - chord * off.dot(chord)).length() > tolerance:
			return false
	return true


## The same line without its sharp corners, nowhere lower: the highest within `reach` points, averaged over as many.
static func _rounded(line: PackedFloat32Array, reach: int) -> PackedFloat32Array:
	var turned := line.duplicate()
	for i in turned.size():
		turned[i] = -turned[i]
	var round_line := _under(turned, reach)
	for i in round_line.size():
		round_line[i] = -round_line[i]
	return round_line


## A smooth line that nowhere passes over `heights`: the lowest within `reach` points, averaged over as many.
static func _under(heights: PackedFloat32Array, reach: int) -> PackedFloat32Array:
	var count := heights.size()
	var lowest := PackedFloat32Array()
	var line := PackedFloat32Array()
	for i in count:
		var least := INF
		for j in range(maxi(i - reach, 0), mini(i + reach, count - 1) + 1):
			least = minf(least, heights[j])
		lowest.append(least)
	for i in count:
		var sum := 0.0
		for j in range(i - reach, i + reach + 1):
			sum += lowest[clampi(j, 0, count - 1)]
		line.append(minf(sum / (2 * reach + 1), heights[i]))
	return line


static func _cell(at: Vector2) -> Vector2i:
	return Vector2i((at / CELL).floor())


## The height a strand's middle needs at a point to lie on the strands already there (-INF: none in reach).
func _over_others(at: Vector2, radius: float, step: float) -> float:
	var height := -INF
	var home := _cell(at)
	for x in range(-1, 2):
		for y in range(-1, 2):
			for index: int in _grid.get(home + Vector2i(x, y), PackedInt32Array()):
				var a := _points[index * 2]
				var b := _points[index * 2 + 1]
				var flat_a := Vector2(a.x, a.z)
				var flat_b := Vector2(b.x, b.z)
				var t := clampf((at - flat_a).dot(flat_b - flat_a) / maxf((flat_b - flat_a).length_squared(), 1e-12), 0.0, 1.0)
				var between := _between(at.distance_to(flat_a.lerp(flat_b, t)), radius + _radii[index], step)
				if between > 0.0:
					height = maxf(height, lerpf(a.y, b.y, t) + between)
	return height


## Where a strand crosses its own earlier turns: (point above, point below, meters between their middles).
static func _own_crossings(plan: PackedVector2Array, radius: float, step: float) -> Array[Vector3]:
	var pairs: Array[Vector3] = []
	var cells: Dictionary[Vector2i, PackedInt32Array] = {}
	var skip := ceili((radius * 8.0 + step * 2.0) / step)  # neighbours along the strand are not a crossing
	for i in plan.size():
		var home := _cell(plan[i])
		for x in range(-1, 2):
			for y in range(-1, 2):
				for j: int in cells.get(home + Vector2i(x, y), PackedInt32Array()):
					if i - j < skip:
						continue
					var between := _between(plan[i].distance_to(plan[j]), radius * 2.0, step * 1.5)
					if between > 0.0:
						pairs.append(Vector3(i, j, between))
		if not cells.has(home):
			cells[home] = PackedInt32Array()
		cells[home].append(i)
	return pairs


## How far apart in height two round strands lie whose middles are `apart` on the plan. Points stand for the `step` around
## them, so that a crossing between two points is not missed. 0: they do not touch.
static func _between(apart: float, both: float, step: float) -> float:
	var near := maxf(apart - step * 0.5, 0.0)
	return sqrt(both * both - near * near) if near < both else 0.0


## Spreads each lift along the strand: the line of a heavy bar over a peg, level at the peg and flat again where it
## lands. A higher peg is felt further away, by the fourth root of its height.
static func _ease(lifts: PackedFloat32Array, step: float, reach: float) -> PackedFloat32Array:
	var count := lifts.size()
	var eased := PackedFloat32Array()
	eased.resize(count)
	for i in count:
		var lift := lifts[i]
		if lift <= 0.00002:
			continue
		var length := reach * pow(lift / 0.01, 0.25)
		var steps := floori(length / step)
		for j in range(maxi(i - steps, 0), mini(i + steps, count - 1) + 1):
			var out := absf(j - i) * step / length
			var left := 1.0 - out
			eased[j] = maxf(eased[j], lift * left * left * left * (1.0 + 3.0 * out))
	return eased
