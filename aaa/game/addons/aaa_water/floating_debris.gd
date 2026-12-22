@tool
class_name AaaFloatingDebris
extends MultiMeshInstance3D
## Dead leaves and twigs lying on the standing water of an AaaWetnessMap: only where the water is deep enough to
## carry them, most of them blown together against a shoreline, each cupped and flush with the surface. Built when the
## scene loads (deterministic for a `seed`), never saved.

## The map whose water carries them.
@export var wetness: NodePath:
	set(value):
		wetness = value
		_queue_build()
## Pieces per square meter of water.
@export_range(0.0, 200.0, 0.5) var density := 12.0:
	set(value):
		density = value
		_queue_build()
## Length of a piece, smallest and largest (meters).
@export var length_range := Vector2(0.025, 0.075):
	set(value):
		length_range = value
		_queue_build()
## Share of the pieces the wind has pushed to the water's edge.
@export_range(0.0, 1.0, 0.01) var gathered := 0.7:
	set(value):
		gathered = value
		_queue_build()
## Least water that floats a piece (meters).
@export_range(0.0, 0.05, 0.0001, "suffix:m") var least_depth := 0.0012:
	set(value):
		least_depth = value
		_queue_build()
@warning_ignore("shadowed_global_identifier")
@export var seed := 0:
	set(value):
		seed = value
		_queue_build()

## Deeper than this a spot counts as open water, not shoreline (meters).
const SHORE_DEPTH := 0.0028
const COLOURS: Array[Color] = [
	Color(0.30, 0.19, 0.09), Color(0.42, 0.28, 0.12), Color(0.21, 0.14, 0.08), Color(0.50, 0.38, 0.17), Color(0.27, 0.24, 0.11),
]

var _queued := false


func _ready() -> void:
	_queue_build()


func _queue_build() -> void:
	if not is_inside_tree() or _queued:
		return
	_queued = true
	_build.call_deferred()


func _build() -> void:
	_queued = false
	multimesh = null
	var map := get_node_or_null(wetness) as AaaWetnessMap
	if map == null:
		return
	var placed := place(map)
	if placed.is_empty():
		return
	var fresh := MultiMesh.new()
	fresh.transform_format = MultiMesh.TRANSFORM_3D
	fresh.use_colors = true
	fresh.mesh = _leaf_mesh()
	fresh.instance_count = placed.size()
	var random := RandomNumberGenerator.new()
	random.seed = hash([seed, "colour"])
	var to_local_space := global_transform.affine_inverse()
	for i in placed.size():
		fresh.set_instance_transform(i, to_local_space * placed[i])
		var colour := COLOURS[random.randi_range(0, COLOURS.size() - 1)] * random.randf_range(0.7, 1.2)
		fresh.set_instance_color(i, Color(colour.r, colour.g, colour.b))
	multimesh = fresh


## World transforms of the pieces on `map`'s water. Candidates fall evenly over the area; open water keeps few of them
## and the shoreline the rest, so the share gathered at the edge follows `gathered` wherever the puddles are.
func place(map: AaaWetnessMap) -> Array[Transform3D]:
	var found: Array[Transform3D] = []
	var random := RandomNumberGenerator.new()
	random.seed = hash([seed, "place"])
	const TRIES := 3.0
	var corner := map.global_position - Vector3(map.size.x, 0.0, map.size.y) * 0.5
	for i in int(map.size.x * map.size.y * density * TRIES):
		var at := corner + Vector3(random.randf() * map.size.x, 0.0, random.randf() * map.size.y)
		var keep := random.randf() * TRIES
		var yaw := random.randf() * TAU
		var length := random.randf_range(length_range.x, length_range.y)
		var width := random.randf_range(0.35, 0.7)
		var cup := random.randf_range(0.4, 1.4)
		var depth := map.clearance_at(at)
		if depth < least_depth:
			continue
		if keep > (3.0 * gathered if depth < SHORE_DEPTH else 1.0 - gathered):
			continue
		var turned := Basis(Vector3.UP, yaw).scaled_local(Vector3(length, length * cup, length * width))
		found.append(Transform3D(turned, Vector3(at.x, map.global_position.y + depth + 0.0004, at.z)))
	return found


## A leaf 1 m long along X, pointed at both ends, its rim curled up off the water; scaled per instance.
static func _leaf_mesh() -> ArrayMesh:
	const ALONG := 7
	const ACROSS := 4
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in ALONG + 1:
		var u := float(i) / ALONG
		var half := 0.5 * pow(sin(PI * u), 0.75) * (1.0 - 0.25 * u) + 0.012
		for k in ACROSS + 1:
			var v := float(k) / ACROSS * 2.0 - 1.0
			var ragged := 1.0 + 0.10 * sin(float(i) * 2.4) * absf(v)
			var lift := 0.10 * v * v * sin(PI * u) + 0.16 * pow(absf(u - 0.45) * 2.0, 2.5) - 0.02 * (1.0 - absf(v))
			tool.set_uv(Vector2(u, v * 0.5 + 0.5))
			tool.add_vertex(Vector3(u - 0.5, maxf(lift, 0.0), v * half * ragged))
	for i in ALONG:
		for k in ACROSS:
			var a := i * (ACROSS + 1) + k
			for index: int in [a, a + ACROSS + 1, a + 1, a + 1, a + ACROSS + 1, a + ACROSS + 2]:
				tool.add_index(index)
	tool.generate_normals()
	var material := StandardMaterial3D.new()
	material.vertex_color_use_as_albedo = true
	material.vertex_color_is_srgb = true
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.roughness = 0.45  # soaked through
	tool.set_material(material)
	return tool.commit()
