extends SceneTree
## Builds heads and grooms and prints what came out, for tests/test_character.py:
##
##     godot --headless --path game --script res://addons/aaa_character/head_check.gd -- <head folder> [groom or rig ...]
##
## Prints "BUILD HEAD {json}": the materials' shaders per mesh, triangles per groom, for each extra groom its triangles at
## full, half and usual density (-1 where AaaHair refused the file), for each extra rig its number of expressions (-1 likewise),
## and what the face did when told to: see _face.


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	AaaHair.at_once = true
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		push_error("usage: head_check.gd -- <head folder> [groom or rig ...]")
		quit(1)
		return
	var head := AaaHead.new()
	head.folder = args[0]
	root.add_child(head)
	var report := {"meshes": {}, "hair": {}, "grooms": [], "rigs": [], "children": head.get_child_count(true)}
	for mesh: MeshInstance3D in head.find_children("*", "MeshInstance3D", true, false):
		if mesh is AaaHair:
			report["hair"][str(mesh.name)] = _triangles(mesh.mesh)
			continue
		var shaders := []
		for surface in mesh.mesh.get_surface_count():
			var material := mesh.get_surface_override_material(surface)
			shaders.append(material.shader.resource_path.get_file() if material is ShaderMaterial else "standard")
		report["meshes"][str(mesh.name)] = shaders
	# A close-up asks for every strand, and gives them back.
	head.hair_density = 1.0
	report["close_up"] = {}
	for hair: AaaHair in head.find_children("*", "AaaHair", true, false):
		report["close_up"][str(hair.name)] = _triangles(hair.mesh)
	head.hair_density = AaaHair.USUAL
	head.rebuild()
	report["children_after_rebuild"] = head.get_child_count(true)
	report["face"] = _face(head)
	for path in args.slice(1):
		if path.get_extension() == "rig":
			var rig := AaaFaceRig.load_file(path)
			report["rigs"].append(-1 if rig == null else rig.expressions)
			continue
		report["grooms"].append([_triangles(AaaHair.build(path, 1.0)), _triangles(AaaHair.build(path, 0.5)), _triangles(AaaHair.build(path))])
		report["roots"] = _roots(AaaHair.build(path))
	print("BUILD HEAD %s" % JSON.stringify(report))
	quit()


## What reaches the shaders and the eyes: a smile, a gaze, a look at a point, an animated property, 20 s of idle life.
func _face(head: AaaHead) -> Dictionary:
	var out := {"expressions": head.expressions()}
	head.set_expression("mouthSmile_L", 0.75)
	head._process(0.0)
	out["smile"] = _strengths(head)
	head.set("expression/jawOpen", 0.5)
	out["by_property"] = head.get_expression("jawOpen")
	head.set("expression/jawOpen", 0.0)
	head.set_expression("mouthSmile_L", 0.0)

	var eye := head.find_child("EyeL", true, false) as Node3D
	head.look_at_point(head.to_global(Vector3(1.0, 0.0, 1.0)))
	out["gaze_at_point"] = [head.gaze.x, head.gaze.y]
	head.gaze = Vector2(20.0, 10.0)
	head._process(0.0)
	var way := eye.basis.z
	out["eye_turned"] = [rad_to_deg(atan2(way.x, way.z)), rad_to_deg(asin(way.y))]
	out["lids_follow"] = _strengths(head)

	head.gaze = Vector2.ZERO
	head.alive = 1.0
	var blinks := []
	for frame in 1200:
		head._process(1.0 / 60.0)
		blinks.append(snappedf(_strengths(head).get("eyeBlink_L", 0.0), 0.001))
	out["blinks"] = blinks
	head.alive = 0.0
	head._process(0.0)
	out["at_rest"] = _strengths(head)

	# A neck that turns 30 degrees under a head that also moves off: only the neck's own turn counts.
	var skin := (head.find_child("Skin", true, false) as MeshInstance3D).get_surface_override_material(0) as ShaderMaterial
	var neck_rest := Transform3D(Basis.IDENTITY, Vector3(0.0, -0.1, 0.0))
	var gone := Transform3D(Basis(Vector3.RIGHT, 0.4), Vector3(3.0, 1.0, 2.0))
	var turned := Transform3D(Basis(Vector3.UP, deg_to_rad(30.0)), neck_rest.origin)
	head.follow_neck(gone * neck_rest, gone, neck_rest, Transform3D.IDENTITY)
	out["neck_still"] = skin.get_shader_parameter("rig_neck_moved")
	head.follow_neck(gone * turned, gone, neck_rest, Transform3D.IDENTITY)
	var bend: Projection = skin.get_shader_parameter("rig_neck")
	var point := Transform3D(bend) * Vector3(0.0, -0.1, 0.05)
	out["neck_turned"] = [skin.get_shader_parameter("rig_neck_moved"), point.x, point.y, point.z]
	head.neck_movement = Transform3D.IDENTITY
	return out


## The expressions the skin's shader is showing.
func _strengths(head: AaaHead) -> Dictionary:
	var skin := (head.find_child("Skin", true, false) as MeshInstance3D).get_surface_override_material(0) as ShaderMaterial
	var packed: PackedVector2Array = skin.get_shader_parameter("rig_strength")
	var out := {}
	for i: int in skin.get_shader_parameter("rig_used"):
		out[head.expressions()[int(packed[i].x)]] = packed[i].y
	return out


## Where the strands of a groom stand, from left to right.
func _roots(mesh: ArrayMesh) -> Array:
	var out := {}
	if mesh != null:
		var arrays := mesh.surface_get_arrays(0)
		for v: int in arrays[Mesh.ARRAY_VERTEX].size():
			if arrays[Mesh.ARRAY_TEX_UV][v].y == 0.0:
				out[arrays[Mesh.ARRAY_VERTEX][v].x] = true
	var at := out.keys()
	at.sort()
	return at


func _triangles(mesh: Mesh) -> int:
	return -1 if mesh == null else mesh.surface_get_array_index_len(0) / 3
