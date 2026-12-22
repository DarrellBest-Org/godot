extends RefCounted
## Finds where big debris comes to rest on a heap: shared by large_debris.gd (timbers, slabs) and metal_debris.gd.

## The rubble field the pieces lie on (rubble_field.gd, asked through its `surface_at`). Null: a flat floor at Y = 0.
var heap: Node = null
## Where the middles of the pieces fall (meters, X and Z, an ellipse's diameters).
var footprint := Vector2.ONE
## Walls and other limits, in X and Z.
var bounds := Rect2(-100.0, -100.0, 200.0, 200.0)
## How deep a piece may sink into the heap (meters).
var sink := 0.0
## The widest gap under any piece placed so far (meters).
var highest_gap := 0.0


func ground(x: float, z: float) -> float:
	return heap.call(&"surface_at", x, z) if heap != null else 0.0


## A random point in the footprint, and the way out from its middle (radians).
func pick(rng: RandomNumberGenerator) -> Vector3:
	var around := rng.randf() * TAU
	var out := sqrt(rng.randf())
	return Vector3(cos(around) * footprint.x * 0.5 * out, sin(around) * footprint.y * 0.5 * out, around)


## A resting place for a flat piece of this size (length along X, width along Z). The piece follows the line between the
## ground under its two ends and the slope across it, then rises until nothing pokes through it by more than `sink`.
## A basis of zero size when none fits inside `bounds`.
func rest(rng: RandomNumberGenerator, extent: Vector3) -> Transform3D:
	for attempt in 12:
		var at := pick(rng)
		var middle := Vector2(at.x, at.y)
		# Falling debris slides: long pieces point down the heap more often than along it.
		var yaw := at.z + rng.randf_range(-0.9, 0.9)
		var along := Vector2(cos(yaw), sin(yaw))
		var across := Vector2(-along.y, along.x)
		var reach := along.abs() * extent.x * 0.5 + across.abs() * extent.z * 0.5
		if not bounds.encloses(Rect2(middle - reach, reach * 2.0)):
			continue
		var end_a := middle - along * extent.x * 0.5
		var end_b := middle + along * extent.x * 0.5
		var side_a := middle - across * extent.z * 0.5
		var side_b := middle + across * extent.z * 0.5
		var x_axis := Vector3(along.x * extent.x, ground(end_b.x, end_b.y) - ground(end_a.x, end_a.y), along.y * extent.x).normalized()
		var z_axis := Vector3(across.x * extent.z, ground(side_b.x, side_b.y) - ground(side_a.x, side_a.y), across.y * extent.z).normalized()
		var y_axis := z_axis.cross(x_axis).normalized()
		var basis := Basis(x_axis, y_axis, x_axis.cross(y_axis).normalized())
		var rise := -INF
		var clear := INF
		for i in 9:
			for j in 3:
				var under := basis * Vector3((i / 8.0 - 0.5) * extent.x, -0.5 * extent.y, (j / 2.0 - 0.5) * extent.z)
				var height := ground(middle.x + under.x, middle.y + under.z) - under.y
				rise = maxf(rise, height)
				clear = minf(clear, height)
		highest_gap = maxf(highest_gap, rise - sink - clear)
		return Transform3D(basis, Vector3(middle.x, rise - sink, middle.y))
	return Transform3D(Basis.from_scale(Vector3.ZERO), Vector3.ZERO)
