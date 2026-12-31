class_name AaaDecalSeams
extends RefCounted
## A small level of named seams, each with its own AaaDecalScatter aimed at it: the places where a projected decal is
## smeared or cut. Used by decal_check.gd (`aaa decal-gate`). Each bay is a Node3D named after its seam, with an
## `aaa_seam` marker on it. `flush_joint` is the control: two panels that meet flat, where a decal may cross.

const NAMES: Array[String] = [
	"inner_corner", "outer_corner", "chamfer", "pillar", "pilaster", "doorway", "wall_foot", "wall_top", "floor_step",
	"flush_joint",
]
const BAY := 8.0
const COUNT := 14


static func build(avoid_seams: bool, scatter_seed: int, textures: Array[Texture2D]) -> Node3D:
	var level := Node3D.new()
	level.name = "decal_seams"
	for i in NAMES.size():
		var bay := Node3D.new()
		bay.name = NAMES[i]
		@warning_ignore("integer_division")
		bay.position = Vector3(BAY * (i % 5), 0.0, BAY * (i / 5))
		level.add_child(bay)
		var seam := _shape(bay)
		var marker := Marker3D.new()
		marker.name = "seam_" + NAMES[i]
		marker.position = seam
		marker.add_to_group(&"aaa_seam", true)
		bay.add_child(marker)
		var scatter := AaaDecalScatter.new()
		scatter.name = "scatter"
		scatter.textures = textures
		scatter.position = seam
		scatter.region = Vector3(2.4, 2.0, 2.4)
		scatter.count = COUNT
		scatter.width_range = Vector2(0.3, 0.6)
		scatter.spacing = 0.3
		scatter.scatter_seed = scatter_seed + i
		scatter.avoid_seams = avoid_seams
		if NAMES[i] == "floor_step":
			scatter.surfaces = AaaDecalScatter.Surfaces.FLOORS
		bay.add_child(scatter)
	return level


## Builds the bay's meshes; returns where its seam is. Every visible wall faces +Z, or +X round a corner.
static func _shape(bay: Node3D) -> Vector3:
	match String(bay.name):
		"inner_corner":
			_box(bay, Vector3(3.0, 3.0, 0.2), Vector3(1.5, 1.5, -0.1))
			_box(bay, Vector3(0.2, 3.0, 3.2), Vector3(-0.1, 1.5, 1.4))
			return Vector3(0.0, 1.5, 0.0)
		"outer_corner":
			_box(bay, Vector3(2.0, 3.0, 2.0), Vector3(-1.0, 1.5, -1.0))
			return Vector3(0.0, 1.5, 0.0)
		"chamfer":
			_prism(bay, [Vector2(-2.0, 0.0), Vector2(-0.3, 0.0), Vector2(0.3, -0.6), Vector2(0.3, -2.0), Vector2(-2.0, -2.0)])
			return Vector3(0.0, 1.5, -0.3)
		"pillar":
			var cylinder := CylinderMesh.new()
			cylinder.top_radius = 0.35
			cylinder.bottom_radius = 0.35
			cylinder.height = 3.0
			_mesh(bay, cylinder, Vector3(0.0, 1.5, 0.0))
			return Vector3(0.0, 1.5, 0.35)
		"pilaster":
			_box(bay, Vector3(4.0, 3.0, 0.2), Vector3(0.0, 1.5, -0.1))
			_box(bay, Vector3(0.8, 3.0, 0.3), Vector3(0.4, 1.5, -0.05))
			return Vector3(0.0, 1.5, 0.0)
		"doorway":
			_box(bay, Vector3(2.0, 3.0, 0.2), Vector3(-1.0, 1.5, -0.1))
			_box(bay, Vector3(2.0, 3.0, 0.2), Vector3(2.0, 1.5, -0.1))
			return Vector3(0.0, 1.5, 0.0)
		"wall_foot":
			_box(bay, Vector3(4.0, 3.0, 0.2), Vector3(0.0, 1.5, -0.1))
			_box(bay, Vector3(4.0, 0.2, 4.0), Vector3(0.0, -0.1, 0.0))
			return Vector3.ZERO
		"wall_top":
			_box(bay, Vector3(4.0, 2.0, 0.2), Vector3(0.0, 1.0, -0.1))
			return Vector3(0.0, 2.0, 0.0)
		"floor_step":
			_box(bay, Vector3(2.0, 0.2, 4.0), Vector3(-1.0, -0.1, 0.0))
			_box(bay, Vector3(2.0, 0.2, 4.0), Vector3(1.0, 0.0, 0.0))
			return Vector3.ZERO
		_:
			_box(bay, Vector3(2.0, 3.0, 0.2), Vector3(-1.0, 1.5, -0.1))
			_box(bay, Vector3(2.0, 3.0, 0.2), Vector3(1.0, 1.5, -0.1))
			return Vector3(0.0, 1.5, 0.0)


static func _box(bay: Node3D, size: Vector3, at: Vector3) -> void:
	var box := BoxMesh.new()
	box.size = size
	_mesh(bay, box, at)


static func _mesh(bay: Node3D, mesh: Mesh, at: Vector3) -> void:
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.position = at
	var plaster := StandardMaterial3D.new()
	plaster.albedo_color = Color(0.62, 0.6, 0.56)
	instance.material_override = plaster
	bay.add_child(instance)


## Upright walls 3 m high along an outline (x, z), its solid side on the right as it is walked.
static func _prism(bay: Node3D, outline: Array[Vector2]) -> void:
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in outline.size():
		var from := outline[i]
		var to := outline[(i + 1) % outline.size()]
		var a := Vector3(from.x, 0.0, from.y)
		var b := Vector3(to.x, 0.0, to.y)
		var up := Vector3.UP * 3.0
		tool.set_normal((b - a).cross(up).normalized())
		for corner: Vector3 in [a, a + up, b + up, a, b + up, b]:
			tool.add_vertex(corner)
	_mesh(bay, tool.commit(), Vector3.ZERO)
