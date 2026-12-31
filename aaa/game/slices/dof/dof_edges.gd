extends "res://slices/dof/dof_check.gd"
## Draws the two cases with edges between sharp and blurred things for `aaa dof-edges`, and writes down what is in them
## so that Blender can path-trace the same (blender_scripts/dof_render.py):
##
##     godot --path game --script res://slices/dof/dof_edges.gd -- <request.json>
##
## The request: `out` (folder), `width`, `height`, `f_stop`, `points` (on the lens, in the accumulation). Drawn as the
## HIGH preset draws: its MSAA and its rings. Per case: <case>_{sharp,ours}.rgbh and <case>_poses.rgbh, raw linear
## RGB half floats as in dof_check.gd. Also picture_<n>.png, what the quads show, and scene.json, written last.

const EDGE_CASES: PackedStringArray = ["bar", "near"]


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: dof_edges.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	_size = Vector2i(int(request["width"]), int(request["height"]))
	_stop = float(request["f_stop"])
	_build()
	var pictures: Array[Texture2D] = []
	var cases := {}
	for case in EDGE_CASES:
		_scene.case = case
		use_high(_viewport)
		for kind: String in ["sharp", "ours"]:
			_lens(kind)
			await _picture(out.path_join("%s_%s.rgbh" % [case, kind]), FRAMES["msaa"])
		_lens("sharp")
		await _truth(out.path_join("%s_poses.rgbh" % case), int(request["points"]))
		cases[case] = _quads(_scene.get_node(case), pictures)
	for i in pictures.size():
		var image := pictures[i].get_image()
		image.clear_mipmaps()
		image.save_png(out.path_join("picture_%d.png" % i))
	var file := FileAccess.open(out.path_join("scene.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"size": [_size.x, _size.y], "f_stop": _stop, "points": int(request["points"]), "focus_m": Scene.FOCUS,
		"focal_mm": Scene.FOCAL_MM, "sensor_mm": Scene.SENSOR_MM, "fov_degrees": Scene.field_of_view(),
		"rings": _effect().rings, "cases": cases,
	}, "\t", true, true))
	file.close()
	print("BUILD DOF_EDGES %d cases" % cases.size())
	quit(0)


## What the HIGH preset sets that a depth of field sees.
static func use_high(viewport: Viewport) -> void:
	AaaDepthOfField.ring_limit = AaaQuality.PRESETS["high"]["dof_rings"]
	viewport.msaa_3d = AaaQuality.PRESETS["high"]["msaa"]


## Every quad of a case: its corners in the world (upper left, upper right, lower right, lower left), and what it shows.
func _quads(group: Node, pictures: Array[Texture2D]) -> Array:
	var quads := []
	for child: MeshInstance3D in group.get_children():
		var material := child.material_override as ShaderMaterial
		var picture: Texture2D = material.get_shader_parameter(&"picture")
		if picture not in pictures:
			pictures.append(picture)
		var half := (child.mesh as QuadMesh).size * 0.5
		var corners := []
		for corner: Vector2 in [Vector2(-1, 1), Vector2(1, 1), Vector2(1, -1), Vector2(-1, -1)]:
			var at := child.global_transform * Vector3(corner.x * half.x, corner.y * half.y, 0.0)
			corners.append([at.x, at.y, at.z])
		var repeats: Vector2 = material.get_shader_parameter(&"repeats")
		var tint: Vector3 = material.get_shader_parameter(&"tint")
		quads.append({"name": String(child.name), "corners": corners, "picture": pictures.find(picture),
			"repeats": [repeats.x, repeats.y], "light": tint.x})
	return quads
