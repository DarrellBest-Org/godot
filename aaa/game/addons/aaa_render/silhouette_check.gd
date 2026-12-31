extends SceneTree
## Draws the outline of one displaced tile for `aaa silhouette` (R21): the same tile as a real mesh, with parallax
## occlusion mapping and flat, from two named grazing angles, on a clear background.
##
##     godot --path game --script res://addons/aaa_render/silhouette_check.gd -- <request.json>
##
## The request: `out` (folder), `width`, `height`, `step_m` (the mesh's grid). The tile is pom_check.gd's setts, 40 mm
## deep, with the outer joints on its edges and a plain skirt below them. Writes <view>_<mode>.png (alpha = the tile
## covers the pixel), heights.f32 (the height field at the mesh's vertices, rows from the far edge, 32-bit floats) and
## scene.json. blender_scripts/silhouette_render.py builds the reference from the last two: it shares the height field
## with these pictures and nothing else.

const PomCheck := preload("res://addons/aaa_render/pom_check.gd")

const DEPTH := 0.04
const TILE := Vector2(1.28, 1.32)  # 8 setts by 12 rows
const SKIRT := 0.06  # how far the tile's sides reach down, deeper than any joint
const MODES := ["mesh", "pom", "flat"]
## Camera degrees above the tile. Both are above pom_surface's grazing fade, so parallax mapping runs in full.
const VIEWS := {"grazing": 15.0, "low": 7.0}
const DISTANCE := 2.0
const FOV := 40.0
const HEIGHT_PASS := """
render_mode unshaded;
varying vec3 at;
void vertex() {
	at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}
void fragment() {
	ALBEDO = vec3(clamp(field(at.xz, 0.0), 0.0, 1.0));
}
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: silhouette_check.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	var step := float(request["step_m"])
	var cells := Vector2i(roundi(TILE.x / step), roundi(TILE.y / step))
	var heights := await _read_heights(cells)
	var file := FileAccess.open(out.path_join("heights.f32"), FileAccess.WRITE)
	file.store_buffer(heights.to_byte_array())
	file.close()

	var view := _viewport(Vector2i(int(request["width"]), int(request["height"])))
	view.transparent_bg = true
	_light(view)
	var camera := Camera3D.new()
	camera.fov = FOV
	camera.near = 0.05
	camera.far = 20.0
	view.add_child(camera)
	var tiles := {
		"mesh": [_top(cells, _material(PomCheck.TRUTH)), _skirt(cells, heights)],
		"pom": [_top(Vector2i.ONE, _material(PomCheck.POM)), _skirt(Vector2i.ONE, PackedFloat32Array([1.0, 1.0, 1.0, 1.0]))],
		"flat": [_top(Vector2i.ONE, _material(PomCheck.TRUTH)), _skirt(Vector2i.ONE, PackedFloat32Array([1.0, 1.0, 1.0, 1.0]))],
	}
	(tiles["flat"][0].material_override as ShaderMaterial).set_shader_parameter(&"displaced", false)
	for mode: String in tiles:
		for part: MeshInstance3D in tiles[mode]:
			view.add_child(part)

	var cameras := {}
	for name: String in VIEWS:
		var angle := deg_to_rad(VIEWS[name])
		camera.look_at_from_position(Vector3(0.0, sin(angle), cos(angle)) * DISTANCE, Vector3.ZERO)
		var basis := camera.global_basis
		cameras[name] = {
			"elevation_degrees": VIEWS[name], "fov_degrees": FOV, "origin": _list(camera.global_position),
			"basis": [_list(basis.x), _list(basis.y), _list(basis.z)],
		}
		for mode: String in MODES:
			for shown: String in tiles:
				for part: MeshInstance3D in tiles[shown]:
					part.visible = shown == mode
			for i in 3:
				await RenderingServer.frame_post_draw
			view.get_texture().get_image().save_png(out.path_join("%s_%s.png" % [name, mode]))
	file = FileAccess.open(out.path_join("scene.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"driver": RenderingServer.get_video_adapter_api_version(), "size": [view.size.x, view.size.y],
		"tile_m": [TILE.x, TILE.y], "depth_m": DEPTH, "skirt_m": SKIRT, "cells": [cells.x, cells.y],
		"modes": MODES, "views": cameras,
	}, "\t", true, true))
	file.close()
	print("BUILD SILHOUETTE %d views" % VIEWS.size())
	quit(0)


func _viewport(size: Vector2i) -> SubViewport:
	var view := SubViewport.new()
	view.size = size
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(view)
	return view


func _material(code: String) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = Shader.new()
	material.shader.code = PomCheck.FIELD + code
	if code != HEIGHT_PASS:
		material.set_shader_parameter(&"pom_depth_m", DEPTH)
	return material


## The height at every vertex, drawn by the GPU from straight above with one pixel centred on each vertex: the mesh
## shader and parallax mapping run this same code.
func _read_heights(cells: Vector2i) -> PackedFloat32Array:
	var view := _viewport(cells + Vector2i.ONE)
	view.use_hdr_2d = true  # linear half floats: 0.02 mm steps at worst
	var quad := MeshInstance3D.new()
	quad.mesh = PlaneMesh.new()
	(quad.mesh as PlaneMesh).size = TILE * 1.1
	quad.material_override = _material(HEIGHT_PASS)
	view.add_child(quad)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = TILE.y * (cells.y + 1.0) / cells.y
	view.add_child(camera)
	camera.look_at_from_position(Vector3.UP, Vector3.ZERO, Vector3.FORWARD)
	for i in 3:
		await RenderingServer.frame_post_draw
	var image := view.get_texture().get_image()
	image.convert(Image.FORMAT_RF)
	view.queue_free()
	return image.get_data().to_float32_array()


func _light(view: SubViewport) -> void:
	var environment := Environment.new()
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color.WHITE
	environment.ambient_light_energy = 0.35
	var world := WorldEnvironment.new()
	world.environment = environment
	view.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.light_energy = 2.0
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	sun.directional_shadow_max_distance = 6.0
	sun.shadow_bias = 0.01
	sun.shadow_normal_bias = 0.3
	view.add_child(sun)
	sun.look_at_from_position(Vector3(-0.66, 0.64, 0.38), Vector3.ZERO)


func _place(cell: Vector2i, cells: Vector2i) -> Vector3:
	return Vector3(TILE.x * (float(cell.x) / cells.x - 0.5), 0.0, TILE.y * (float(cell.y) / cells.y - 0.5))


func _top(cells: Vector2i, material: Material) -> MeshInstance3D:
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var indices := PackedInt32Array()
	for z in cells.y + 1:
		for x in cells.x + 1:
			vertices.append(_place(Vector2i(x, z), cells))
	normals.resize(vertices.size())
	normals.fill(Vector3.UP)
	for z in cells.y:
		for x in cells.x:
			var corner := z * (cells.x + 1) + x
			for offset: int in [0, 1, cells.x + 1, 1, cells.x + 2, cells.x + 1]:
				indices.append(corner + offset)
	return _instance(vertices, normals, indices, material)


## The tile's four sides, from the relief's edge down, and its underside.
func _skirt(cells: Vector2i, heights: PackedFloat32Array) -> MeshInstance3D:
	var rim: Array[Vector2i] = []
	for x in cells.x:
		rim.append(Vector2i(x, 0))
	for z in cells.y:
		rim.append(Vector2i(cells.x, z))
	for x in cells.x:
		rim.append(Vector2i(cells.x - x, cells.y))
	for z in cells.y:
		rim.append(Vector2i(0, cells.y - z))
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var indices := PackedInt32Array()
	for i in rim.size():
		for cell: Vector2i in [rim[i], rim[(i + 1) % rim.size()]]:
			var at := _place(cell, cells)
			vertices.append(at + Vector3.DOWN * (1.0 - heights[cell.y * (cells.x + 1) + cell.x]) * DEPTH)
			vertices.append(at + Vector3.DOWN * SKIRT)
		var along := vertices[4 * i + 3] - vertices[4 * i + 1]
		for n in 4:
			normals.append(along.cross(Vector3.UP).normalized())
		for offset: int in [0, 1, 2, 2, 1, 3]:
			indices.append(4 * i + offset)
	# A floor, so that a hairline crack between the relief (placed by the GPU) and its sides cannot show the background.
	var first := vertices.size()
	for corner: Vector2i in [Vector2i.ZERO, Vector2i(cells.x, 0), Vector2i(0, cells.y), cells]:
		vertices.append(_place(corner, cells) + Vector3.DOWN * SKIRT)
		normals.append(Vector3.DOWN)
	for offset: int in [0, 1, 2, 2, 1, 3]:
		indices.append(first + offset)
	var stone := StandardMaterial3D.new()
	stone.albedo_color = Color(0.3, 0.3, 0.3)
	stone.cull_mode = BaseMaterial3D.CULL_DISABLED
	return _instance(vertices, normals, indices, stone)


func _instance(
	vertices: PackedVector3Array, normals: PackedVector3Array, indices: PackedInt32Array, material: Material
) -> MeshInstance3D:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.extra_cull_margin = 0.1
	return instance


func _list(vector: Vector3) -> Array:
	return [vector.x, vector.y, vector.z]
