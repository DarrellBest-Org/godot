extends RefCounted
## Soup of convex polygons that litter meshes are made from (litter_paper.gd, litter_card.gd), and what they share:
## folding, resting on the floor, turning into a mesh.

## Corners of each polygon, clockwise from its front, with their texture coordinates and one colour a polygon.
var faces: Array[PackedVector3Array] = []
var uvs: Array[PackedVector2Array] = []
var colors: PackedColorArray = []


func add(corners: PackedVector3Array, uv: PackedVector2Array, color := Color.BLACK) -> void:
	faces.append(corners)
	uvs.append(uv)
	colors.append(color)


## A flat sheet in the XZ plane, its middle at the origin, cut into `columns` x `rows`. Its texture runs 0 to 1.
func add_sheet(size: Vector2, columns: int, rows: int, color := Color.BLACK) -> void:
	for row in rows:
		for column in columns:
			var uv := PackedVector2Array()
			var corners := PackedVector3Array()
			for step: Vector2i in [Vector2i(0, 0), Vector2i(1, 0), Vector2i(1, 1), Vector2i(0, 1)]:
				var at := Vector2(float(column + step.x) / columns, float(row + step.y) / rows)
				uv.append(at)
				corners.append(Vector3((at.x - 0.5) * size.x, 0.0, (at.y - 0.5) * size.y))
			add(corners, uv, color)


## Folds everything above `plane` back down through it. A reflection keeps every length, so paper folded this way
## stays paper: flat facets between straight sharp creases, never stretched. A crease turns by twice the angle between
## the plane and the sheet.
func fold(plane: Plane) -> void:
	var kept_faces: Array[PackedVector3Array] = []
	var kept_uvs: Array[PackedVector2Array] = []
	var kept_colors := PackedColorArray()
	for index in faces.size():
		var corners := faces[index]
		var uv := uvs[index]
		var heights := PackedFloat32Array()
		var highest := -INF
		var lowest := INF
		for corner in corners:
			var height := plane.distance_to(corner)
			heights.append(height)
			highest = maxf(highest, height)
			lowest = minf(lowest, height)
		if highest <= 1e-5:
			kept_faces.append(corners)
			kept_uvs.append(uv)
			kept_colors.append(colors[index])
			continue
		for side: float in [1.0, -1.0]:
			if (highest if side > 0.0 else -lowest) <= 1e-5:
				continue
			var part := PackedVector3Array()
			var part_uv := PackedVector2Array()
			for i in corners.size():
				var next := (i + 1) % corners.size()
				var from := heights[i] * side
				var to := heights[next] * side
				if from >= 0.0:
					part.append(corners[i] - plane.normal * (2.0 * heights[i] if side > 0.0 else 0.0))
					part_uv.append(uv[i])
				if (from > 0.0 and to < 0.0) or (from < 0.0 and to > 0.0):
					part.append(corners[i].lerp(corners[next], from / (from - to)))
					part_uv.append(uv[i].lerp(uv[next], from / (from - to)))
			if part.size() >= 3:
				kept_faces.append(part)
				kept_uvs.append(part_uv)
				kept_colors.append(colors[index])
	faces = kept_faces
	uvs = kept_uvs
	colors = kept_colors


## Moves every corner through `move` (Vector3 to Vector3). The same corner must always land in the same place.
func warp(move: Callable) -> void:
	for index in faces.size():
		var corners := faces[index]
		for i in corners.size():
			corners[i] = move.call(corners[i])
		faces[index] = corners


## Lays the piece on a floor at Y = 0 as it would come to rest: turned until the points it stands on surround its middle.
## The plane under it that is highest below the middle is the one it rests on.
func settle() -> void:
	var points := PackedVector3Array()
	var middle := Vector3.ZERO
	for corners in faces:
		points.append_array(corners)
	for point in points:
		middle += point / points.size()
	var slope := Vector2.ZERO
	var best := slope
	var best_height := -INF
	var step := 0.4
	for i in 60:
		var low := INF
		var lowest := Vector3.ZERO
		for point in points:
			var arm := point - middle
			var height := arm.y - slope.x * arm.x - slope.y * arm.z
			if height < low:
				low = height
				lowest = arm
		if low > best_height:
			best_height = low
			best = slope
		var pull := Vector2(lowest.x, lowest.z)
		if pull.length() < 1e-6:
			break
		slope -= pull.normalized() * step
		step *= 0.88
	var normal := Vector3(-best.x, 1.0, -best.y).normalized()
	var turn := Quaternion(normal, Vector3.UP)
	var low := INF
	for point in points:
		low = minf(low, (turn * (point - middle)).y)
	warp(func(point: Vector3) -> Vector3: return turn * (point - middle) - Vector3(0.0, low, 0.0))


## `softness`: 0 shades every facet flat, 1 smooths over all creases.
func commit(softness: float) -> ArrayMesh:
	var shared: Dictionary[Vector3i, Vector3] = {}
	var normals := PackedVector3Array()
	for corners in faces:
		var cross := Vector3.ZERO
		for i in range(1, corners.size() - 1):
			cross += (corners[i + 1] - corners[0]).cross(corners[i] - corners[0])
		normals.append(cross.normalized())
	if softness > 0.0:
		for index in faces.size():
			for i in faces[index].size():
				var key := _key(index, i)
				shared[key] = shared.get(key, Vector3.ZERO) + normals[index]
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for index in faces.size():
		var corners := faces[index]
		for i in range(1, corners.size() - 1):
			for k: int in [0, i, i + 1]:
				var normal := normals[index]
				if softness > 0.0:
					var smooth := shared[_key(index, k)]
					if smooth.length() > 0.1:
						normal = normal.lerp(smooth.normalized(), softness).normalized()
				tool.set_normal(normal if normal != Vector3.ZERO else Vector3.UP)
				tool.set_uv(uvs[index][k])
				tool.set_color(colors[index])
				tool.add_vertex(corners[k])
	tool.index()
	return tool.commit()


## Corners that were one point of the sheet share a place in the texture, however the sheet is folded.
func _key(index: int, corner: int) -> Vector3i:
	var uv := uvs[index][corner]
	return Vector3i(roundi(uv.x * 20000.0), roundi(uv.y * 20000.0), roundi(colors[index].r * 255.0) * 256 + roundi(colors[index].g * 255.0))


## A direction, even over the sphere.
static func direction(rng: RandomNumberGenerator) -> Vector3:
	var height := rng.randf_range(-1.0, 1.0)
	var flat := Vector2.from_angle(rng.randf() * TAU) * sqrt(1.0 - height * height)
	return Vector3(flat.x, height, flat.y)
