@tool
extends Node3D
## Example scene for `aaa_perception`: a lit corridor (`x in [-3, 3]`, `z in [-11, 3]`), a central 1 m pillar at
## `(0, 1.5, -4)` giving partial and full cover, a shadowed alcove (`x in [3, 9]`, `z in [-11, -5]`) where target
## illumination drops to `dark_corner_illumination`, an L-shaped navigation mesh connecting the corridor around the
## dividing wall into the dark corner, and two perceivers (`GuardCorridor`, `GuardCorner`) watching an `Intruder`.

const DARK_CORNER := AABB(Vector3(3.0, -0.5, -11.0), Vector3(6.0, 4.0, 6.0))

@export_range(0.0, 1.0, 0.05) var dark_corner_illumination := 0.2
@export var lit_illumination := 1.0

var _intruder: Node3D = null


func _ready() -> void:
	_build_geometry()
	_build_navmesh()
	_build_markers()
	_intruder = get_node_or_null(^"Intruder") as Node3D
	var mgr := get_node_or_null(^"PerceptionManager")
	if mgr != null and is_inside_tree():
		var nav_map := get_world_3d().navigation_map
		NavigationServer3D.map_set_active(nav_map, true)
		NavigationServer3D.map_set_use_async_iterations(nav_map, false)
		NavigationServer3D.map_force_update(nav_map)
		mgr.set(&"navigation_map", nav_map)
	_update_intruder_light()


func _physics_process(_delta: float) -> void:
	if not Engine.is_editor_hint():
		_update_intruder_light()


func is_in_dark_corner(world_pos: Vector3) -> bool:
	return DARK_CORNER.has_point(world_pos)


func _update_intruder_light() -> void:
	if not is_instance_valid(_intruder):
		return
	var dark := is_in_dark_corner(_intruder.global_position)
	_intruder.set(&"illumination", dark_corner_illumination if dark else lit_illumination)


func _build_geometry() -> void:
	var geom := Node3D.new()
	geom.name = "Geometry"
	add_child(geom)
	var floor_lit := _mat(Color(0.58, 0.56, 0.52))
	var floor_dark := _mat(Color(0.14, 0.15, 0.18))
	var wall_mat := _mat(Color(0.42, 0.43, 0.46))
	var pillar_mat := _mat(Color(0.52, 0.47, 0.42))

	_box(geom, "FloorCorridor", Vector3(0.0, -0.1, -4.0), Vector3(6.0, 0.2, 14.0), floor_lit)
	_box(geom, "FloorDarkCorner", Vector3(6.0, -0.1, -8.0), Vector3(6.0, 0.2, 6.0), floor_dark)
	_box(geom, "WallWest", Vector3(-3.2, 1.5, -4.0), Vector3(0.4, 3.0, 14.4), wall_mat)
	_box(geom, "WallSouth", Vector3(0.0, 1.5, 3.2), Vector3(6.4, 3.0, 0.4), wall_mat)
	_box(geom, "WallNorth", Vector3(3.0, 1.5, -11.2), Vector3(12.4, 3.0, 0.4), wall_mat)
	_box(geom, "WallAlcoveEast", Vector3(9.2, 1.5, -8.0), Vector3(0.4, 3.0, 6.4), wall_mat)
	_box(geom, "WallAlcoveSouth", Vector3(6.0, 1.5, -4.8), Vector3(6.4, 3.0, 0.4), wall_mat)
	_box(geom, "WallDivider", Vector3(3.2, 1.5, -1.0), Vector3(0.4, 3.0, 8.4), wall_mat)
	_box(geom, "Pillar", Vector3(0.0, 1.5, -4.0), Vector3(1.0, 3.0, 1.0), pillar_mat)


func _build_navmesh() -> void:
	# Exact 4-vertex convex quads on a 0.25 m grid wrapping around the pillar into the dark corner.
	var xs := PackedFloat32Array([-2.5, -0.75, 0.75, 2.5])
	var zs := PackedFloat32Array([2.5, -3.25, -4.75, -5.5, -10.5])
	var verts := PackedVector3Array()
	for z in zs:
		for x in xs:
			verts.append(Vector3(x, 0.0, z))
	var alcove_se := verts.size()
	verts.append(Vector3(8.5, 0.0, -5.5))
	var alcove_ne := verts.size()
	verts.append(Vector3(8.5, 0.0, -10.5))
	var nav := NavigationMesh.new()
	nav.set_vertices(verts)
	for iz in zs.size() - 1:
		for ix in xs.size() - 1:
			if iz == 1 and ix == 1:
				continue  # pillar footprint
			var r0 := iz * xs.size() + ix
			var r1 := (iz + 1) * xs.size() + ix
			nav.add_polygon(PackedInt32Array([r0, r1, r1 + 1, r0 + 1]))
	# Connect dark corner alcove along the shared edge (x = 2.6, z in [-5.4, -10.6]).
	nav.add_polygon(PackedInt32Array([3 * xs.size() + 3, 4 * xs.size() + 3, alcove_ne, alcove_se]))
	var region := NavigationRegion3D.new()
	region.name = "NavRegion"
	region.navigation_mesh = nav
	NavigationServer3D.region_set_use_async_iterations(region.get_rid(), false)
	add_child(region)


func _build_markers() -> void:
	var guard_mat := _mat(Color(0.25, 0.45, 0.8))
	var target_mat := _mat(Color(0.85, 0.38, 0.22))
	for guard_name in [&"GuardCorridor", &"GuardCorner"]:
		var g := get_node_or_null(NodePath(guard_name)) as Node3D
		if g != null:
			_capsule(g, Vector3(0.0, -0.7, 0.0), guard_mat)
	var intruder := get_node_or_null(^"Intruder") as Node3D
	if intruder != null:
		_capsule(intruder, Vector3(0.0, 0.9, 0.0), target_mat)


func _box(parent: Node3D, node_name: String, pos: Vector3, sz: Vector3, mat: Material) -> void:
	var body := StaticBody3D.new()
	body.name = node_name
	body.position = pos
	var col := CollisionShape3D.new()
	var shape := BoxShape3D.new()
	shape.size = sz
	col.shape = shape
	body.add_child(col)
	var mesh_inst := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = sz
	mesh_inst.mesh = mesh
	mesh_inst.material_override = mat
	body.add_child(mesh_inst)
	parent.add_child(body)


func _capsule(parent: Node3D, offset: Vector3, mat: Material) -> void:
	var mesh_inst := MeshInstance3D.new()
	mesh_inst.name = "BodyMesh"
	var cap := CapsuleMesh.new()
	cap.radius = 0.25
	cap.height = 1.75
	mesh_inst.mesh = cap
	mesh_inst.material_override = mat
	mesh_inst.position = offset
	parent.add_child(mesh_inst)


func _mat(color: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = 0.85
	return m
