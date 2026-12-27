class_name AaaPcgGround
extends RefCounted
## Small ground-query interface for procedural placement: height (metres) and unit surface normal at world `(x, z)`.
## Ships with three implementations: a flat plane (`flat`), an analytical or heightmap Callable (`from_callable`),
## and a 3D physics vertical raycast (`from_physics`). Subclasses may override `sample(x, z)`.

enum Kind { FLAT, CALLABLE, PHYSICS }

var _kind := Kind.FLAT
var _height := 0.0
var _normal := Vector3.UP
var _height_fn: Callable
var _normal_fn: Callable
var _eps := 0.05
var _space: PhysicsDirectSpaceState3D
var _top_y := 500.0
var _bottom_y := -500.0
var _query: PhysicsRayQueryParameters3D


## Flat plane at `height` metres with unit `normal` (defaults to horizontal y = 0).
static func flat(height: float = 0.0, normal: Vector3 = Vector3.UP) -> AaaPcgGround:
	var g := AaaPcgGround.new()
	g._kind = Kind.FLAT
	g._height = height
	g._normal = normal.normalized()
	return g


## Ground driven by a Callable. `height_fn(x, z)` may return either a Dictionary `{"height": y, "normal": n}`
## (empty `{}` for no hit) or a float height in metres (NAN for no hit). When `height_fn` returns a float and
## `normal_fn` is omitted, normals are estimated by central finite differences with step `eps` metres.
static func from_callable(height_fn: Callable, normal_fn: Callable = Callable(), eps: float = 0.05) -> AaaPcgGround:
	var g := AaaPcgGround.new()
	g._kind = Kind.CALLABLE
	g._height_fn = height_fn
	g._normal_fn = normal_fn
	g._eps = maxf(eps, 1e-4)
	return g


## Ground sampled by casting vertical physics rays from `top_y` down to `bottom_y` metres through `space`.
static func from_physics(space: PhysicsDirectSpaceState3D, top_y: float = 500.0, bottom_y: float = -500.0,
		collision_mask: int = 0xffffffff) -> AaaPcgGround:
	var g := AaaPcgGround.new()
	g._kind = Kind.PHYSICS
	g._space = space
	g._top_y = top_y
	g._bottom_y = bottom_y
	g._query = PhysicsRayQueryParameters3D.create(Vector3(0.0, top_y, 0.0), Vector3(0.0, bottom_y, 0.0), collision_mask)
	return g


## Samples height (metres) and unit normal at world `(x, z)`. Returns `{"height": float, "normal": Vector3}`, or
## `{}` when there is no ground at `(x, z)` (e.g. a physics ray miss).
func sample(x: float, z: float) -> Dictionary:
	var h := sample_vec4(x, z)
	if is_nan(h.w):
		return {}
	return {"height": h.w, "normal": Vector3(h.x, h.y, h.z)}


## Allocation-free sample: `(normal.x, normal.y, normal.z, height)`, with `w = NAN` when there is no hit.
func sample_vec4(x: float, z: float) -> Vector4:
	match _kind:
		Kind.FLAT:
			return Vector4(_normal.x, _normal.y, _normal.z, _height)
		Kind.CALLABLE:
			var v: Variant = _height_fn.call(x, z)
			if v is Dictionary:
				var d: Dictionary = v
				if d.is_empty():
					return Vector4(0.0, 1.0, 0.0, NAN)
				var n: Vector3 = (d["normal"] as Vector3).normalized()
				return Vector4(n.x, n.y, n.z, float(d["height"]))
			var y := float(v)
			if is_nan(y):
				return Vector4(0.0, 1.0, 0.0, NAN)
			var n := Vector3.UP
			if _normal_fn.is_valid():
				n = (_normal_fn.call(x, z) as Vector3).normalized()
			else:
				var hx := float(_height_fn.call(x + _eps, z)) - float(_height_fn.call(x - _eps, z))
				var hz := float(_height_fn.call(x, z + _eps)) - float(_height_fn.call(x, z - _eps))
				n = Vector3(-hx, 2.0 * _eps, -hz).normalized()
			return Vector4(n.x, n.y, n.z, y)
		Kind.PHYSICS:
			if _space == null:
				return Vector4(0.0, 1.0, 0.0, NAN)
			_query.from = Vector3(x, _top_y, z)
			_query.to = Vector3(x, _bottom_y, z)
			var hit := _space.intersect_ray(_query)
			if hit.is_empty():
				return Vector4(0.0, 1.0, 0.0, NAN)
			var n := (hit["normal"] as Vector3).normalized()
			return Vector4(n.x, n.y, n.z, (hit["position"] as Vector3).y)
	return Vector4(0.0, 1.0, 0.0, NAN)


## Whether several threads may sample at once: a physics ground may not, and a Callable must be written for it.
func is_thread_safe() -> bool:
	return _kind != Kind.PHYSICS


## Convenience height query in metres (`NAN` on miss).
func height_at(x: float, z: float) -> float:
	return sample_vec4(x, z).w


## Convenience unit normal query (`Vector3.UP` on miss).
func normal_at(x: float, z: float) -> Vector3:
	var v := sample_vec4(x, z)
	return Vector3.UP if is_nan(v.w) else Vector3(v.x, v.y, v.z)
