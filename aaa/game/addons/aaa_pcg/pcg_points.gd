class_name AaaPcgPoints
extends RefCounted
## Structure-of-arrays point batch flowing between PCG nodes. Packed arrays keep 100k+ point graphs fast in
## GDScript with minimal heap churn. Each point carries a stable 63-bit id, world position (metres), ground
## normal, yaw (radians), alignment factor to the ground normal (0..1), local scale, pruning priority and
## footprint radius (metres).

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
## Maximum elements sorted in one 21-bit packed-index chunk (indices 0..2,097,151); larger batches chunk and merge.
const PACKED_INDEX_LIMIT := 1 << 21

var ids := PackedInt64Array()
var positions := PackedVector3Array()
var normals := PackedVector3Array()
var yaws := PackedFloat32Array()
var aligns := PackedFloat32Array()
var scales := PackedVector3Array()
var priorities := PackedFloat32Array()
var radii := PackedFloat32Array()


func size() -> int:
	return ids.size()


func is_empty() -> bool:
	return ids.is_empty()


func reserve(n: int) -> void:
	ids.resize(n)
	positions.resize(n)
	normals.resize(n)
	yaws.resize(n)
	aligns.resize(n)
	scales.resize(n)
	priorities.resize(n)
	radii.resize(n)


func append_point(id: int, pos: Vector3, normal: Vector3, yaw: float = 0.0, align: float = 0.0,
		scale: Vector3 = Vector3.ONE, priority: float = 0.0, radius: float = 0.0) -> void:
	ids.append(id)
	positions.append(pos)
	normals.append(normal)
	yaws.append(yaw)
	aligns.append(align)
	scales.append(scale)
	priorities.append(priority)
	radii.append(radius)


func set_point(i: int, id: int, pos: Vector3, normal: Vector3, yaw: float, align: float,
		scale: Vector3, priority: float, radius: float) -> void:
	ids[i] = id
	positions[i] = pos
	normals[i] = normal
	yaws[i] = yaw
	aligns[i] = align
	scales[i] = scale
	priorities[i] = priority
	radii[i] = radius


func append_all(other: AaaPcgPoints) -> void:
	ids.append_array(other.ids)
	positions.append_array(other.positions)
	normals.append_array(other.normals)
	yaws.append_array(other.yaws)
	aligns.append_array(other.aligns)
	scales.append_array(other.scales)
	priorities.append_array(other.priorities)
	radii.append_array(other.radii)


## Returns a new batch holding only the points at `keep` indices.
func subset(keep: PackedInt32Array) -> AaaPcgPoints:
	var out := AaaPcgPoints.new()
	var n := keep.size()
	out.reserve(n)
	for k in n:
		var i := keep[k]
		out.ids[k] = ids[i]
		out.positions[k] = positions[i]
		out.normals[k] = normals[i]
		out.yaws[k] = yaws[i]
		out.aligns[k] = aligns[i]
		out.scales[k] = scales[i]
		out.priorities[k] = priorities[i]
		out.radii[k] = radii[i]
	return out


func duplicate_batch() -> AaaPcgPoints:
	var out := AaaPcgPoints.new()
	out.ids = ids.duplicate()
	out.positions = positions.duplicate()
	out.normals = normals.duplicate()
	out.yaws = yaws.duplicate()
	out.aligns = aligns.duplicate()
	out.scales = scales.duplicate()
	out.priorities = priorities.duplicate()
	out.radii = radii.duplicate()
	return out


## Right-handed world Transform3D for point `i`: shortest-arc tilt from +Y to the aligned up vector, yaw about
## that up vector, then local scale. For flat upright points (`align == 0`, `yaw == 0`), equals `Basis.IDENTITY`.
func transform_of(i: int) -> Transform3D:
	var a := aligns[i]
	var tilt := Basis.IDENTITY
	if a > 0.0 and normals[i].y < 0.999999:
		var up := Vector3.UP.lerp(normals[i], a).normalized()
		if up.y < -0.999999:
			tilt = Basis(Vector3.RIGHT, PI)
		elif up.y < 0.999999:
			tilt = Basis(Vector3.UP.cross(up).normalized(), acos(clampf(up.y, -1.0, 1.0)))
	var basis := (tilt * Basis(Vector3.UP, yaws[i])).scaled_local(scales[i])
	return Transform3D(basis, positions[i])


## Float32-safe margin padding (metres) for `Rect2.grow()` at large world coordinates where ULP reaches ~1 mm.
static func coord_eps(r: Rect2) -> float:
	return maxf(1e-3, (absf(r.position.x) + absf(r.position.y) + r.size.x + r.size.y) * 1e-5)


## Builds an intrusive linked-list spatial hash over XZ with cell size `cell` metres: `{"heads": Dictionary, "next": PackedInt32Array}`.
func spatial_hash(cell: float) -> Dictionary:
	var inv := 1.0 / (maxf(cell, 1e-4) * 1.0001)
	var heads := {}
	var next := PackedInt32Array()
	var n := positions.size()
	next.resize(n)
	for i in n:
		var p := positions[i]
		var key := PcgHash.spatial_key(floori(p.x * inv), floori(p.z * inv))
		next[i] = heads.get(key, -1)
		heads[key] = i
	return {"heads": heads, "next": next, "inv": inv}


## Indices sorting `primary` in ascending 64-bit order (breaking exact ties by optional `secondary`). Uses C++
## `PackedInt64Array.sort()` on 21-bit packed-index chunks of at most `chunk_limit` elements and pairwise-merges
## chunks when `primary.size() > chunk_limit`, removing any upper limit on batch size.
static func canonical_order(primary: PackedInt64Array, secondary: PackedInt64Array = PackedInt64Array(),
		chunk_limit: int = PACKED_INDEX_LIMIT) -> PackedInt32Array:
	var n := primary.size()
	if n == 0:
		return PackedInt32Array()
	var limit := clampi(chunk_limit, 1, PACKED_INDEX_LIMIT)
	var has_sec := secondary.size() == n
	if n <= limit:
		return _sort_chunk(primary, secondary, has_sec, 0, n)
	var runs: Array[PackedInt32Array] = []
	var start := 0
	while start < n:
		var count := mini(limit, n - start)
		runs.append(_sort_chunk(primary, secondary, has_sec, start, count))
		start += count
	while runs.size() > 1:
		var merged: Array[PackedInt32Array] = []
		var r := 0
		while r < runs.size():
			if r + 1 >= runs.size():
				merged.append(runs[r])
			else:
				merged.append(_merge_runs(runs[r], runs[r + 1], primary, secondary, has_sec))
			r += 2
		runs = merged
	return runs[0]


static func _sort_chunk(primary: PackedInt64Array, secondary: PackedInt64Array, has_sec: bool,
		start: int, count: int) -> PackedInt32Array:
	var keys := PackedInt64Array()
	keys.resize(count)
	for local_i in count:
		keys[local_i] = ((primary[start + local_i] >> 21) << 21) | local_i
	keys.sort()
	var order := PackedInt32Array()
	order.resize(count)
	for k in count:
		order[k] = start + (keys[k] & 0x1fffff)
	for k in range(1, count):
		var j := k
		while j > 0:
			var a := order[j - 1]
			var b := order[j]
			if primary[a] > primary[b] or (has_sec and primary[a] == primary[b] and secondary[a] > secondary[b]):
				order[j - 1] = b
				order[j] = a
				j -= 1
			else:
				break
	return order


static func _merge_runs(left: PackedInt32Array, right: PackedInt32Array, primary: PackedInt64Array,
		secondary: PackedInt64Array, has_sec: bool) -> PackedInt32Array:
	var nl := left.size()
	var nr := right.size()
	var out := PackedInt32Array()
	out.resize(nl + nr)
	var il := 0
	var ir := 0
	var w := 0
	while il < nl and ir < nr:
		var a := left[il]
		var b := right[ir]
		if primary[a] < primary[b] or (primary[a] == primary[b] and (not has_sec or secondary[a] <= secondary[b])):
			out[w] = a
			il += 1
		else:
			out[w] = b
			ir += 1
		w += 1
	while il < nl:
		out[w] = left[il]
		il += 1
		w += 1
	while ir < nr:
		out[w] = right[ir]
		ir += 1
		w += 1
	return out


## Flattens optional `curve`, `polyline` and `polylines` properties into a list of XZ-ready 3D polylines.
static func extract_polylines(curve: Curve3D, polyline: PackedVector3Array,
		polylines: Array[PackedVector3Array]) -> Array[PackedVector3Array]:
	var out: Array[PackedVector3Array] = []
	if curve != null and curve.point_count >= 2:
		var baked := curve.get_baked_points()
		if baked.size() >= 2:
			out.append(baked)
	elif polyline.size() >= 2:
		out.append(polyline)
	for line in polylines:
		if line.size() >= 2:
			out.append(line)
	return out
