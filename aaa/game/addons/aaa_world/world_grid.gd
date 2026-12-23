class_name AaaWorldGrid
extends RefCounted
## The arithmetic of a square tile grid on the ground plane, with no nodes: which cells lie within a radius, how far a
## cell is, in what order to load them. World positions are GDScript floats (64 bit), never Vector3 (32 bit), so the
## answers stay exact tens of kilometres out. Cell (i, j) covers [i, i + 1) x [j, j + 1) cell sizes in x and z.


static func cell_at(x: float, z: float, size: float) -> Vector2i:
	return Vector2i(floori(x / size), floori(z / size))


## Metres from a point to the nearest point of a cell (0 inside it). Radii are compared with this, so everything nearer
## than the load radius is in a loaded cell.
static func distance_to(cell: Vector2i, x: float, z: float, size: float) -> float:
	var dx := maxf(maxf(cell.x * size - x, x - (cell.x + 1) * size), 0.0)
	var dz := maxf(maxf(cell.y * size - z, z - (cell.y + 1) * size), 0.0)
	return sqrt(dx * dx + dz * dz)


## Every cell within `radius` of the point.
static func cells_within(x: float, z: float, size: float, radius: float) -> Array[Vector2i]:
	var cells: Array[Vector2i] = []
	for i in range(floori((x - radius) / size), floori((x + radius) / size) + 1):
		var dx := maxf(maxf(i * size - x, x - (i + 1) * size), 0.0)
		if dx > radius:
			continue
		var reach := sqrt(radius * radius - dx * dx)
		for j in range(floori((z - reach) / size), floori((z + reach) / size) + 1):
			var cell := Vector2i(i, j)
			if distance_to(cell, x, z, size) <= radius:
				cells.append(cell)
	return cells


## Load order, lowest first: the distance now plus the distance from where the point will be. Near cells come first, and
## of two equally near ones the one ahead.
static func priority(
	cell: Vector2i, x: float, z: float, velocity_x: float, velocity_z: float, look_ahead: float, size: float
) -> float:
	return (
		distance_to(cell, x, z, size)
		+ distance_to(cell, x + velocity_x * look_ahead, z + velocity_z * look_ahead, size)
	)
