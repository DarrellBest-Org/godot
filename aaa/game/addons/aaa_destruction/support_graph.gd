class_name AaaSupportGraph
extends RefCounted
## Which pieces of a broken wall still stand: pure logic with no nodes and no physics, safe to use on a worker thread
## (one thread at a time per graph).
##
## Pieces are numbered. Two pieces that share a cut face are linked, and a piece that touches the ground or an anchor is
## a support. `solve()` answers which pieces must fall after some were taken out (`kill()`):
##
## 1. **Reach.** A piece's level is the length of its shortest way to a support, where a link to a piece it sits on
##    counts 1 and any other link `ASIDE`. No way to a support: it falls.
## 2. **Load.** Each piece passes its own weight and all it carries to its neighbours of a lower level, shared by how
##    much each link can hold. A link holds `shared area x strength`, and up to `BEARING` times that when the piece sits
##    on the other: concrete takes far more squeezing than pulling or shearing.
## 3. **Crack.** A piece with more to carry than those links hold first leans on the pieces beside and above it, up to
##    `LEAN` links away, that have other ways down. If they cannot carry it together either, it cracks loose, and
##    `solve()` again finds what that brings down.
##
## Only what a hit changed is worked out again: levels where the way to a support was lost, loads downhill of that.
## The result is the same, to the bit, as solving everything from the start (`solve_all()`).

const GRAVITY := 9.81
## How much more a link holds in pure squeeze than in shear or pull.
const BEARING := 20.0
## Length of a link to a piece that is not underneath, so weight goes down before it goes sideways.
const ASIDE := 3
## Cut faces under this share of the smaller piece's largest face are slivers and link nothing.
const SLIVER := 0.04
## How many links away a piece finds help before it cracks.
const LEAN := 3
const FAR := 1 << 30
## Outward normals of a box's sides, by side number.
const SIDES: Array[Vector3] = [Vector3.BACK, Vector3.FORWARD, Vector3.RIGHT, Vector3.LEFT, Vector3.UP, Vector3.DOWN]

var alive := PackedByteArray()
var ground := PackedByteArray()
## Way to the nearest support; 0 is a support, -1 is out of the graph or not solved yet.
var level := PackedInt32Array()
## Newtons.
var weight := PackedFloat32Array()
## Own weight plus everything carried, in newtons, and what the links to lower levels can hold. Not kept for supports.
var burden := PackedFloat32Array()
var grip := PackedFloat32Array()

# Links of piece v are first[v] ..< last[v] in the three link arrays: the neighbour, the newtons v can hang on it, and
# the newtons it can hang on v.
var _first := PackedInt32Array()
var _last := PackedInt32Array()
var _nb := PackedInt32Array()
var _hold := PackedFloat32Array()
var _lean := PackedFloat32Array()
var _fresh := PackedInt32Array()  # pieces that have no level yet
var _seeds := PackedInt32Array()  # pieces next to one that was taken out
# Pieces carrying more than their own links hold, each with the group that helps it (empty: not judged yet). The answer
# stands until something in the group is worked out again.
var _over: Dictionary[int, PackedInt32Array] = {}
var _redone := PackedInt32Array()  # the round of solving a piece's load was last worked out in
var _round := 0
var _mark := PackedInt32Array()  # the last group a piece was in
var _marks := 0


## Everything about one wall's pieces that does not depend on the rest of the scene, from the `support` entry of each
## chunk of `AaaVoronoiFracture`. `strength` is in N/m^2, `up` is the world's up in the wall's own space.
static func block_from_chunks(parts: Array[Dictionary], density: float, strength: float, up: Vector3) -> Dictionary:
	var n := parts.size()
	var piece_of: Dictionary[int, int] = {}
	var weights := PackedFloat32Array()
	weights.resize(n)
	var biggest := PackedFloat32Array()
	biggest.resize(n)
	var skins: Array = []
	for i in n:
		var part := parts[i]
		piece_of[int(part["index"])] = i
		weights[i] = maxf(float(part["volume"]) * density, 0.001) * GRAVITY
		skins.append(part["skins"])
		for a in part["areas"] as PackedFloat32Array:
			if a > biggest[i]:
				biggest[i] = a
	var from := PackedInt32Array()
	var to := PackedInt32Array()
	var newtons := PackedFloat32Array()
	var rises := PackedFloat32Array()
	var count := PackedInt32Array()
	count.resize(n)
	for i in n:
		var part := parts[i]
		var own := int(part["index"])
		var others: PackedInt32Array = part["neighbours"]
		var areas: PackedFloat32Array = part["areas"]
		var normals: PackedVector3Array = part["normals"]
		for k in others.size():
			var j: int = piece_of.get(others[k], -1)
			if j <= i:
				continue
			var twin := (parts[j]["neighbours"] as PackedInt32Array).find(own)
			if twin == -1:
				continue
			var area := 0.5 * (areas[k] + (parts[j]["areas"] as PackedFloat32Array)[twin])
			if area < SLIVER * minf(biggest[i], biggest[j]):
				continue
			from.append(i)
			to.append(j)
			newtons.append(area * strength)
			rises.append(normals[k].dot(up))
			count[i] += 1
			count[j] += 1
	var firsts := PackedInt32Array()
	firsts.resize(n)
	var total := 0
	for i in n:
		firsts[i] = total
		total += count[i]
	var fill := firsts.duplicate()
	var nb := PackedInt32Array()
	var hold := PackedFloat32Array()
	var lean := PackedFloat32Array()
	nb.resize(total)
	hold.resize(total)
	lean.resize(total)
	for e in from.size():
		var a := from[e]
		var b := to[e]
		# rises > 0: b is above a, so b sits on a.
		var a_on_b := newtons[e] * lerpf(1.0, BEARING, _sits(-rises[e]))
		var b_on_a := newtons[e] * lerpf(1.0, BEARING, _sits(rises[e]))
		var p := fill[a]
		nb[p] = b
		hold[p] = a_on_b
		lean[p] = b_on_a
		fill[a] = p + 1
		p = fill[b]
		nb[p] = a
		hold[p] = b_on_a
		lean[p] = a_on_b
		fill[b] = p + 1
	return {"count": n, "weights": weights, "first": firsts, "last": fill, "nb": nb, "hold": hold, "lean": lean,
			"skins": skins}


func size() -> int:
	return alive.size()


## Adds a wall's pieces and returns the number of the first one.
func add_block(block: Dictionary) -> int:
	var base := alive.size()
	var n: int = block["count"]
	var links := _nb.size()
	var firsts: PackedInt32Array = (block["first"] as PackedInt32Array).duplicate()
	var lasts: PackedInt32Array = (block["last"] as PackedInt32Array).duplicate()
	var nb: PackedInt32Array = (block["nb"] as PackedInt32Array).duplicate()
	if base > 0 or links > 0:
		for i in n:
			firsts[i] += links
			lasts[i] += links
		for i in nb.size():
			nb[i] += base
	_first.append_array(firsts)
	_last.append_array(lasts)
	_nb.append_array(nb)
	_hold.append_array(block["hold"] as PackedFloat32Array)
	_lean.append_array(block["lean"] as PackedFloat32Array)
	weight.append_array(block["weights"] as PackedFloat32Array)
	_grow_nodes(n)
	return base


## Adds one piece without links, such as a wall that is still whole, and returns its number.
func add_piece(newtons: float) -> int:
	var v := alive.size()
	_first.append(_nb.size())
	_last.append(_nb.size())
	weight.append(newtons)
	_grow_nodes(1)
	return v


## Marks a piece as resting on the ground or an anchor. Only before the first `solve()` that sees it.
func set_ground(v: int) -> void:
	ground[v] = 1


## Links pieces across walls. Each joint is `[a, b, pull, squeeze, rise]`: the newtons it holds in shear or pull, those
## it holds with one piece sitting on the other, and the vertical part (-1 to 1) of its normal from a to b.
func add_joints(joints: Array) -> void:
	var extra: Dictionary[int, Array] = {}
	for joint: Array in joints:
		var a: int = joint[0]
		var b: int = joint[1]
		var a_on_b := lerpf(joint[2], joint[3], _sits(-float(joint[4])))
		var b_on_a := lerpf(joint[2], joint[3], _sits(joint[4]))
		if not extra.has(a):
			extra[a] = []
		if not extra.has(b):
			extra[b] = []
		extra[a].append([b, a_on_b, b_on_a])
		extra[b].append([a, b_on_a, a_on_b])
	# A piece's links lie together, so its list moves to the end of the arrays to grow.
	for v: int in extra:
		var from := _first[v]
		var to := _last[v]
		_first[v] = _nb.size()
		_nb.append_array(_nb.slice(from, to))
		_hold.append_array(_hold.slice(from, to))
		_lean.append_array(_lean.slice(from, to))
		for link: Array in extra[v]:
			_nb.append(link[0])
			_hold.append(link[1])
			_lean.append(link[2])
		_last[v] = _nb.size()


## Takes a piece out: it was hit, or its wall is gone.
func kill(v: int) -> void:
	if alive[v] == 0:
		return
	alive[v] = 0
	level[v] = -1
	_over.erase(v)
	for j in range(_first[v], _last[v]):
		if level[_nb[j]] >= 0:
			_seeds.append(_nb[j])


## True when something changed since the last `solve()`.
func is_dirty() -> bool:
	return not _seeds.is_empty() or not _fresh.is_empty()


func neighbours(v: int) -> PackedInt32Array:
	return _nb.slice(_first[v], _last[v])


## What holds piece `v` up, in newtons: its links to neighbours that have a way to a support without it. Right after
## `solve()`.
func held_by_neighbours(v: int) -> float:
	var sum := 0.0
	for j in range(_first[v], _last[v]):
		var u := _nb[j]
		var stands := level[u] == 0
		if level[u] > 0:
			for k in range(_first[u], _last[u]):
				if _nb[k] != v and level[_nb[k]] >= 0 and level[_nb[k]] < level[u]:
					stands = true
					break
		if stands:
			sum += _hold[j]
	return sum


## Brings a piece that `solve()` took out back as a support.
func fix(v: int) -> void:
	alive[v] = 1
	ground[v] = 1
	_fresh.append(v)


func alive_count() -> int:
	return alive.count(1)


func link_count() -> int:
	@warning_ignore("integer_division")
	return _nb.size() / 2


## Bytes held in the graph's arrays.
func memory_bytes() -> int:
	return alive.size() * (2 + 4 * 8) + _nb.size() * 12


## Solves from the start instead of from what changed. Same answer as `solve()`; for the check, and for a new graph.
func solve_all() -> Dictionary:
	_fresh.clear()
	_seeds.clear()
	_over.clear()
	for v in alive.size():
		level[v] = -1
		burden[v] = 0.0
		grip[v] = 0.0
		if alive[v]:
			_fresh.append(v)
	return solve()


## Takes out and returns the pieces that come down now: `fallen` lost every way to a support, `cracked` carried too much.
## Both are sorted. Cracked pieces may bring down more, so solve again while `is_dirty()`.
func solve() -> Dictionary:
	# Locals share the member arrays and are much faster to reach.
	var lv := level
	var nb := _nb
	var hold := _hold
	var lean := _lean
	var first := _first
	var last := _last
	var gnd := ground
	var alv := alive

	# 1. Pieces whose every shortest way to a support is gone lose their level, nearest first.
	var loose := PackedInt32Array()
	var checks: Array[PackedInt32Array] = []
	for v in _seeds:
		if lv[v] > 0:
			_put(checks, lv[v], v)
	var l := 1
	while l < checks.size():
		for v in checks[l]:
			if lv[v] != l:
				continue
			var stands := false
			for j in range(first[v], last[v]):
				var at := lv[nb[j]]
				if at >= 0 and at + (1 if hold[j] > lean[j] else ASIDE) == l:
					stands = true
					break
			if stands:
				continue
			lv[v] = -1
			loose.append(v)
			for j in range(first[v], last[v]):
				var at := lv[nb[j]]
				if at == l + (1 if lean[j] > hold[j] else ASIDE):
					_put(checks, at, nb[j])
		l += 1

	# 2. They and new pieces find the shortest way left, spreading out from the pieces that kept theirs.
	for v in _fresh:
		if alv[v]:
			loose.append(v)
	var spread: Array[PackedInt32Array] = []
	for v in loose:
		var best := FAR
		if gnd[v]:
			best = 0
		else:
			for j in range(first[v], last[v]):
				var at := lv[nb[j]]
				if at >= 0:
					best = mini(best, at + (1 if hold[j] > lean[j] else ASIDE))
		if best < FAR:
			_put(spread, best, v)
	var changed := PackedInt32Array()
	l = 0
	while l < spread.size():
		for v in spread[l]:
			if lv[v] >= 0 and lv[v] <= l:
				continue
			lv[v] = l
			changed.append(v)
			for j in range(first[v], last[v]):
				var u := nb[j]
				var way := l + (1 if lean[j] > hold[j] else ASIDE)
				if lv[u] > way or (lv[u] < 0 and alv[u]):
					_put(spread, way, u)
		l += 1
	var fallen := PackedInt32Array()
	for v in loose:
		if lv[v] < 0:
			fallen.append(v)
			alv[v] = 0
			_over.erase(v)

	# 3. Loads, from the far end inwards, wherever a level changed next door or the load above did. Supports hold
	# anything, so theirs are not kept.
	_round += 1
	var now := _round
	var redone := _redone
	var redo: Array[PackedInt32Array] = []
	for v in _seeds:
		if lv[v] > 0 and redone[v] != now:
			redone[v] = now
			_put(redo, lv[v], v)
	for group: PackedInt32Array in [loose, changed]:
		for v in group:
			if lv[v] > 0 and redone[v] != now:
				redone[v] = now
				_put(redo, lv[v], v)
			for j in range(first[v], last[v]):
				var u := nb[j]
				if lv[u] > 0 and redone[u] != now:
					redone[u] = now
					_put(redo, lv[u], u)
	_seeds.clear()
	_fresh.clear()
	var ld := burden
	var gr := grip
	l = redo.size() - 1
	while l > 0:
		for v in redo[l]:
			var carried := weight[v]
			var held := 0.0
			for j in range(first[v], last[v]):
				var u := nb[j]
				var at := lv[u]
				if at > l:
					carried += ld[u] * lean[j] / gr[u]
				elif at >= 0 and at < l:
					held += hold[j]
			var was_load := ld[v]
			var was_grip := gr[v]
			ld[v] = carried
			gr[v] = held
			if ld[v] > gr[v]:
				_over[v] = PackedInt32Array()
			elif was_load > was_grip:
				_over.erase(v)
			if ld[v] != was_load or gr[v] != was_grip:
				for j in range(first[v], last[v]):
					var u := nb[j]
					var at := lv[u]
					if at > 0 and at < l and redone[u] != now:
						redone[u] = now
						redo[at].append(u)
		l -= 1

	# 4. Which of the overloaded crack: all are judged on the same loads before any is taken out.
	var cracked := PackedInt32Array()
	for v in _over:
		var group := _over[v]
		var same := not group.is_empty()
		for u in group:
			if _redone[u] == _round:
				same = false
				break
		if same:
			continue
		group = _find_help(v)
		_over[v] = group
		if group.is_empty():
			cracked.append(v)
	cracked.sort()
	fallen.sort()
	for v in cracked:
		kill(v)
	return {"fallen": fallen, "cracked": cracked}


## The overloaded piece `v` with the pieces beside and above it that hold what rests on them together, or nothing when
## it finds none. The group grows one link at a time, and what its pieces pass to each other does not count.
func _find_help(v: int) -> PackedInt32Array:
	var lv := level
	var nb := _nb
	var hold := _hold
	var lean := _lean
	var ld := burden
	var gr := grip
	var mark := _mark
	_marks += 1
	var here := _marks
	var group := PackedInt32Array([v])
	mark[v] = here
	var carried := ld[v]
	var held := gr[v]
	var from := 0
	for ring in LEAN:
		var to := group.size()
		for i in range(from, to):
			var a := group[i]
			var la := lv[a]
			for j in range(_first[a], _last[a]):
				var b := nb[j]
				var lb := lv[b]
				if lb < la or lb == 0 or mark[b] == here:
					continue
				mark[b] = here
				group.append(b)
				var out := 0.0
				var passed := 0.0
				for k in range(_first[b], _last[b]):
					var c := nb[k]
					if mark[c] != here:
						continue
					var lc := lv[c]
					if lc < lb:
						out += hold[k]
					elif lc > lb:
						passed += ld[c] * lean[k] / gr[c]
						held -= lean[k]
				carried += ld[b] * (1.0 - out / gr[b]) - passed
				held += gr[b] - out
		if carried <= held:
			return group
		if group.size() == to:
			break
		from = to
	return PackedInt32Array()


func _grow_nodes(n: int) -> void:
	var base := alive.size()
	for i in n:
		alive.append(1)
		ground.append(0)
		level.append(-1)
		burden.append(0.0)
		grip.append(0.0)
		_redone.append(0)
		_mark.append(0)
		_fresh.append(base + i)


## How far a piece sits on the one across a face, 0 to 1, from the vertical part of the face's normal. Faces steeper than
## about 53 degrees only shear.
static func _sits(rise: float) -> float:
	return clampf((rise - 0.6) / 0.4, 0.0, 1.0)


static func _put(buckets: Array[PackedInt32Array], at: int, v: int) -> void:
	while buckets.size() <= at:
		buckets.append(PackedInt32Array())
	buckets[at].append(v)


# --- joints between walls -------------------------------------------------------------------------------------------


## The six sides of a box as one piece's skins: `[side, polygon]`, numbered as `AaaVoronoiFracture` numbers box faces.
static func box_skins(size: Vector3) -> Array:
	var h := size * 0.5
	return [
		[0, PackedVector3Array([Vector3(-h.x, -h.y, h.z), Vector3(-h.x, h.y, h.z), Vector3(h.x, h.y, h.z),
				Vector3(h.x, -h.y, h.z)])],
		[1, PackedVector3Array([Vector3(h.x, -h.y, -h.z), Vector3(h.x, h.y, -h.z), Vector3(-h.x, h.y, -h.z),
				Vector3(-h.x, -h.y, -h.z)])],
		[2, PackedVector3Array([Vector3(h.x, -h.y, h.z), Vector3(h.x, h.y, h.z), Vector3(h.x, h.y, -h.z),
				Vector3(h.x, -h.y, -h.z)])],
		[3, PackedVector3Array([Vector3(-h.x, -h.y, -h.z), Vector3(-h.x, h.y, -h.z), Vector3(-h.x, h.y, h.z),
				Vector3(-h.x, -h.y, h.z)])],
		[4, PackedVector3Array([Vector3(-h.x, h.y, -h.z), Vector3(h.x, h.y, -h.z), Vector3(h.x, h.y, h.z),
				Vector3(-h.x, h.y, h.z)])],
		[5, PackedVector3Array([Vector3(-h.x, -h.y, -h.z), Vector3(-h.x, -h.y, h.z), Vector3(h.x, -h.y, h.z),
				Vector3(h.x, -h.y, -h.z)])],
	]


## Outward normal of a box side by its number.
static func side_normal(side: int) -> Vector3:
	return SIDES[side]


## Distance of a box side from the box's centre.
static func side_reach(side: int, size: Vector3) -> float:
	return absf(side_normal(side).dot(size)) * 0.5


## The normals of a box's six sides and then the middles of those sides, in the space `xform` leads to.
static func box_sides(size: Vector3, xform: Transform3D) -> PackedVector3Array:
	var out := PackedVector3Array()
	out.resize(12)
	for side in 6:
		out[side] = (xform.basis * SIDES[side]).normalized()
		out[side + 6] = xform * (SIDES[side] * side_reach(side, size))
	return out


## Which side of box A lies flat against which side of box B, no farther apart (or sunk in) than `gap` metres:
## `[side_a, side_b, normal from A to B]` in the space both transforms lead to.
static func touching_sides(size_a: Vector3, xform_a: Transform3D, size_b: Vector3, xform_b: Transform3D,
		gap: float) -> Array:
	return flat_sides(box_sides(size_a, xform_a), box_sides(size_b, xform_b), gap)


## The same from the `box_sides()` of both, for a box that is compared more than once.
static func flat_sides(sides_a: PackedVector3Array, sides_b: PackedVector3Array, gap: float) -> Array:
	var out: Array = []
	for sa in 6:
		var na := sides_a[sa]
		for sb in 6:
			if na.dot(sides_b[sb]) <= -0.995 and absf(na.dot(sides_b[sb + 6] - sides_a[sa + 6])) <= gap:
				out.append([sa, sb, na])
	return out


## Shared area of every pair of pieces across two touching sides: `[piece_a, piece_b, area]`. Skins are lists of
## `[side, polygon]` per piece, and an empty list skips the piece.
static func shared_areas(skins_a: Array, xform_a: Transform3D, side_a: int, skins_b: Array, xform_b: Transform3D,
		side_b: int, normal: Vector3) -> Array:
	var u := normal.cross(Vector3.UP if absf(normal.y) < 0.9 else Vector3.RIGHT).normalized()
	var v := normal.cross(u)
	var flat_a := _flatten(skins_a, xform_a, side_a, u, v)
	var flat_b := _flatten(skins_b, xform_b, side_b, u, v)
	var out: Array = []
	for a: Array in flat_a:
		var box: Rect2 = a[2]
		for b: Array in flat_b:
			if not box.intersects(b[2] as Rect2):
				continue
			var area := 0.0
			for poly: PackedVector2Array in Geometry2D.intersect_polygons(a[1], b[1]):
				area += _area_2d(poly)
			if area > 1e-4:
				out.append([a[0], b[0], area])
	return out


static func _flatten(skins: Array, xform: Transform3D, side: int, u: Vector3, v: Vector3) -> Array:
	var out: Array = []
	for i in skins.size():
		for skin: Array in skins[i]:
			if int(skin[0]) != side:
				continue
			var poly := PackedVector2Array()
			var box := Rect2()
			for p in skin[1] as PackedVector3Array:
				var at := xform * p
				var q := Vector2(at.dot(u), at.dot(v))
				box = Rect2(q, Vector2.ZERO) if poly.is_empty() else box.expand(q)
				poly.append(q)
			out.append([i, poly, box])
	return out


static func _area_2d(poly: PackedVector2Array) -> float:
	var twice := 0.0
	for i in poly.size():
		twice += poly[i].cross(poly[(i + 1) % poly.size()])
	return absf(twice) * 0.5
