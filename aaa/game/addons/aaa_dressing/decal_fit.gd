class_name AaaDecalFit
extends RefCounted
## How a projected Decal sits on the triangles in its box: does it land whole on one surface, or does it smear over
## a face it meets at an angle, hang over an edge, or run into something that stands in it?
##
## A decal is painted straight down its -Y, so a face turned away from it by an angle a gets the picture stretched by
## 1 / cos(a). The engine fades such faces by `normal_fade` (scene_forward_clustered.glsl), which is copied here: at
## 0.5 a face at 90 degrees is not painted, but one at 45 degrees still is, at 80 % strength and 1.41 times the length.
##
## Judged by the box, not by the texture's alpha: a transparent margin that hangs over an edge counts as cut.

## The most a picture may be stretched: 1.25 is a face turned by 37 degrees.
const MAX_STRETCH := 1.25
## The share of the decal's rectangle that may be stretched, and that may miss the surface.
const TOLERANCE := 0.01
## A face painted fainter than this is not seen.
const SEEN := 0.1
## A step up to this high (m) does not interrupt a decal: plaster relief, tile joints, rounding.
const PROUD := 0.01
## Steep faces that part the decal at a step, up or down, cut it when they are longer together than this share of the
## decal's shorter side.
const BLOCKED := 0.05
## Points a side at which the rectangle is checked for a surface.
const SAMPLES := 8


## The strength at which a face is painted. `facing`: the cosine of the angle between its normal and the decal's +Y.
static func fade(facing: float, normal_fade: float) -> float:
	return smoothstep(normal_fade, 1.0, facing * 0.5 + 0.5) if normal_fade > 0.0 else 1.0


## `corners`: three per triangle, clockwise from the front, in the decal's space (metres, no scale). Returns
## - `covered`: the share of the decal's rectangle with a surface that takes it;
## - `smeared`: the area painted with more than MAX_STRETCH, over the rectangle's area;
## - `stretch`: the largest stretch of any painted face;
## - `blocked`: the length of the steps in the box, up or down, over the decal's shorter side.
static func measure(corners: PackedVector3Array, size: Vector3, normal_fade: float) -> Dictionary:
	var half := size / 2.0
	var planes: Array[Plane] = [
		Plane(Vector3.RIGHT, half.x), Plane(Vector3.LEFT, half.x), Plane(Vector3.UP, half.y),
		Plane(Vector3.DOWN, half.y), Plane(Vector3.BACK, half.z), Plane(Vector3.FORWARD, half.z),
	]
	var box := AABB(-half, size)
	var rectangle := maxf(size.x * size.z, 1e-9)
	var taken := PackedByteArray()
	taken.resize(SAMPLES * SAMPLES)
	var flat := 0.0
	var smeared := 0.0
	var stretch := 1.0
	var surface := PackedVector3Array()  # the triangles that take the decal
	var steep := []  # [a point just in front of the face, its top, its length seen from above]
	for i in range(0, corners.size() - 2, 3):
		var a := corners[i]
		var b := corners[i + 1]
		var c := corners[i + 2]
		var bounds := AABB(a, Vector3.ZERO).expand(b).expand(c)
		if not bounds.intersects(box):
			continue
		var cross := (c - a).cross(b - a)
		var length := cross.length()
		if length < 1e-12:
			continue
		var facing := cross.y / length
		var takes_it := facing * MAX_STRETCH >= 1.0
		var strength := fade(facing, normal_fade)
		var polygon := PackedVector3Array([a, b, c])
		if not box.encloses(bounds):
			for plane in planes:
				polygon = Geometry3D.clip_polygon(polygon, plane)
				if polygon.is_empty():
					break
			if polygon.size() < 3:
				continue
		var area := _area(polygon)
		if takes_it:
			stretch = maxf(stretch, 1.0 / facing)
			flat += area * facing
			_take_samples(taken, a, b, c, half)
			surface.append_array([a, b, c])
			continue
		if strength > SEEN and area > 1e-9:
			smeared += area
			stretch = maxf(stretch, 1.0 / maxf(absf(facing), 1e-3))
		var outward := Vector2(cross.x, cross.z)
		if outward.length() < 0.6 * length:
			continue  # an underside
		var low := Vector2.INF
		var high := -Vector2.INF
		var top := -INF
		var middle := Vector2.ZERO
		for point in polygon:
			low = low.min(Vector2(point.x, point.z))
			high = high.max(Vector2(point.x, point.z))
			top = maxf(top, point.y)
			middle += Vector2(point.x, point.z) / polygon.size()
		steep.append([middle + outward.normalized() * 0.002, top, low.distance_to(high)])
	var blocked := 0.0
	for face: Array in steep:
		var at: Vector2 = face[0]
		# In front of a hidden face, such as the end of a wall panel against the next, the surface goes on level.
		if absf(at.x) < half.x and absf(at.y) < half.z and face[1] - _height(surface, at) > PROUD:
			blocked += face[2] / minf(size.x, size.z)
			if blocked > 1.0:
				break
	var sampled := float(taken.count(1)) / taken.size()
	return {
		"covered": minf(minf(flat / rectangle, 1.0), sampled), "smeared": smeared / rectangle,
		"stretch": stretch, "blocked": blocked,
	}


static func is_stretched(fit: Dictionary) -> bool:
	return fit["smeared"] > TOLERANCE


static func is_cut(fit: Dictionary) -> bool:
	return fit["covered"] < 1.0 - TOLERANCE or fit["blocked"] > BLOCKED


static func is_clean(fit: Dictionary) -> bool:
	return not is_stretched(fit) and not is_cut(fit)


## The highest surface at a point of the rectangle, or -INF.
static func _height(surface: PackedVector3Array, at: Vector2) -> float:
	var height := -INF
	for i in range(0, surface.size(), 3):
		var weights := _weights(surface[i], surface[i + 1], surface[i + 2], at)
		if weights.x >= -1e-4 and weights.y >= -1e-4 and weights.z >= -1e-4:
			height = maxf(height, surface[i].y * weights.x + surface[i + 1].y * weights.y + surface[i + 2].y * weights.z)
	return height


## Barycentric weights of a point seen from above; all negative for a triangle seen edge on.
static func _weights(a: Vector3, b: Vector3, c: Vector3, at: Vector2) -> Vector3:
	var p := Vector2(a.x, a.z) - at
	var q := Vector2(b.x, b.z) - at
	var r := Vector2(c.x, c.z) - at
	var whole := (q - p).cross(r - p)
	if absf(whole) < 1e-12:
		return -Vector3.ONE
	return Vector3(q.cross(r), r.cross(p), p.cross(q)) / whole


static func _area(polygon: PackedVector3Array) -> float:
	var sum := Vector3.ZERO
	for i in range(1, polygon.size() - 1):
		sum += (polygon[i] - polygon[0]).cross(polygon[i + 1] - polygon[0])
	return sum.length() / 2.0


## Marks the sample points (cell centres of a SAMPLES x SAMPLES grid over the rectangle) that lie on the triangle.
static func _take_samples(taken: PackedByteArray, a: Vector3, b: Vector3, c: Vector3, half: Vector3) -> void:
	var step := Vector2(half.x, half.z) * 2.0 / SAMPLES
	var origin := Vector2(-half.x, -half.z) + step / 2.0
	var p := Vector2(a.x, a.z)
	var q := Vector2(b.x, b.z)
	var r := Vector2(c.x, c.z)
	var low := ((p.min(q).min(r) - origin) / step - Vector2.ONE * 1e-3).ceil().max(Vector2.ZERO)
	var high := ((p.max(q).max(r) - origin) / step + Vector2.ONE * 1e-3).floor().min(Vector2.ONE * (SAMPLES - 1))
	for y in range(int(low.y), int(high.y) + 1):
		for x in range(int(low.x), int(high.x) + 1):
			var weights := _weights(a, b, c, origin + step * Vector2(x, y))
			var height := a.y * weights.x + b.y * weights.y + c.y * weights.z
			if weights.x >= -1e-4 and weights.y >= -1e-4 and weights.z >= -1e-4 and absf(height) <= half.y + 1e-4:
				taken[y * SAMPLES + x] = 1
