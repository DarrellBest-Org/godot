extends "wardrobe_check.gd"
## Grows a dressed body with AaaBodySliders and compares it with a body, a coat and bones that were made that size, for
## tests/test_body_sliders.py:
##
##     godot --path game --script res://addons/aaa_character/body_sliders_check.gd [-- <folder for pictures>]
##
## Prints "BUILD SLIDERS {json}", distances in metres.

const TALL := {"tall_down": 0.8, "tall_up": 1.25}
const WIDE := {"wide_up": 1.3}


func _run() -> void:
	var rig := _grown_rig(BODY, 1.0)
	rig.position = Vector3(0.4, 0.0, -0.3)
	root.add_child(rig)
	var body := _with_shapes(_tube(rig, 0.3, 0.0, 1.8, Color(0.85, 0.6, 0.48)))
	var hidden := PackedByteArray()
	for v: Vector3 in body.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
		hidden.append(1 if v.y > 0.5 and v.y < 1.1 else 0)
	var wardrobe := AaaWardrobe.new()
	wardrobe.skeleton = rig
	wardrobe.body = body
	root.add_child(wardrobe)
	var sliders := AaaBodySliders.new()
	sliders.skeleton = rig
	sliders.wardrobe = wardrobe
	sliders.sliders = {"tall": ["tall_down", "tall_up"], "wide": ["", "wide_up"]}
	for shape: String in TALL:  # The head is left out: it goes with the chest.
		sliders.bone_moves[shape] = {}
		for bone: Array in [["hips", 0.2], ["chest", 0.8], ["tail", 0.3]]:
			sliders.bone_moves[shape][bone[0]] = [0.0, bone[1] * (TALL[shape] - 1.0), 0.0]
	root.add_child(sliders)
	var skin := body.skin

	var coat := _coat()
	_with_shapes(coat.find_child("Tube", true, false))
	var values := [0.3, 0.0, 0.2, 0.1]  # Of "other", tall_down, tall_up and wide_up.
	for i in 4:
		coat.find_child("Tube", true, false).set_blend_shape_value(i, values[i])
	var before := _state(coat)
	wardrobe.wear(&"coat", coat, [hidden])
	_bend(rig)
	rig.set_bone_pose_position(0, rig.get_bone_pose_position(0) + Vector3(0.05, 0.0, 0.0))
	await _frames(2)
	_bend(rig)
	var start := _drawn_tube(body, rig)

	sliders.set_sliders({"tall": 1.0, "wide": 1.0})
	report["grown"] = await _compare(rig, body, coat, 1.25, 1.3)
	report["moved"] = _apart(_drawn_tube(body, rig), start)
	report["head_rest"] = rig.get_bone_global_rest(rig.find_bone("head")).origin.y
	sliders.set("slider/tall", -0.5)
	sliders.set_slider("wide", 0.4)
	report["shrunk"] = await _compare(rig, body, coat, 0.9, 1.12)
	report["by_property"] = [sliders.get("slider/tall"), sliders.get_slider("wide")]
	sliders.set_sliders({"tall": 1.0, "wide": 1.0})

	# Taken off it is as it came, and put on a grown body it is grown.
	report["coat_back"] = wardrobe.take_off(&"coat") == coat and _state(coat) == before and range(4).all(func(i: int) -> bool: return is_equal_approx(coat.find_child("Tube", true, false).get_blend_shape_value(i), values[i]))
	wardrobe.wear(&"coat", coat, [hidden])
	report["worn_later"] = await _compare(rig, body, coat, 1.25, 1.3)

	# A part that has only one of the shapes, and one that has none: they keep their form and go with the bones.
	var plain := _coat()
	wardrobe.wear(&"plain", plain)
	await _frames(2)
	report["without_shapes"] = _apart(_drawn_tube(plain.find_child("Tube", true, false), rig), _held(plain.find_child("Tube", true, false), rig, Vector3.ONE))
	wardrobe.take_off(&"plain").free()
	plain = _coat()
	_with_shapes(plain.find_child("Tube", true, false), {}, WIDE)
	wardrobe.wear(&"plain", plain)
	await _frames(2)
	report["with_one_shape"] = _apart(_drawn_tube(plain.find_child("Tube", true, false), rig), _held(plain.find_child("Tube", true, false), rig, Vector3(1.3, 1.0, 1.3)))
	wardrobe.take_off(&"plain").free()

	# A hat modelled on the body as it was built, put on after it grew.
	var hat := MeshInstance3D.new()
	hat.mesh = SphereMesh.new()
	hat.scale = Vector3.ONE * 0.5
	hat.position = Vector3(0.0, 1.85, 0.0)
	hat.material_override = _paint(Color(0.2, 0.25, 0.3))
	var brim := _with_shapes(_tube(_grown_rig(BODY, 1.0), 0.2, 0.0, 0.1, Color.WHITE))
	var spare := brim.get_parent()
	spare.remove_child(brim)
	spare.free()
	brim.skin = null
	brim.skeleton = NodePath()
	hat.add_child(brim)
	brim.visible = false
	wardrobe.wear(&"hat", hat, [], &"head")
	report["fixed_mesh_shapes"] = [brim.get_blend_shape_value(brim.find_blend_shape_by_name("wide_up")), brim.skin == null]
	await _frames(2)
	var head := rig.find_bone("head")
	report["hat_off_by"] = _place(hat, rig).origin.distance_to(rig.get_bone_global_pose(head) * (Vector3(0.0, 1.85 - 1.4, 0.0)))

	var folder := "" if OS.get_cmdline_user_args().is_empty() else OS.get_cmdline_user_args()[0]
	if folder != "":
		await _line_up(folder, sliders, rig)

	sliders.set_sliders({"tall": 0.0, "wide": 0.0})
	await _frames(2)
	report["back"] = _apart(_drawn_tube(body, rig), start)
	report["skin_back"] = body.skin == skin

	var measured := AaaBodySliders.measure_moves(body, rig, ["tall_up"])
	report["measured"] = [measured["tall_up"]["hips"][1], measured["tall_up"]["chest"][1]]
	var loose := MeshInstance3D.new()
	loose.mesh = BoxMesh.new()
	loose.skeleton = NodePath("..")
	wardrobe.wear(&"loose", loose)
	wardrobe.take_off(&"loose")
	report["implicit_skin_restored"] = loose.skin == null
	loose.free()

	wardrobe.take_off(&"coat").free()
	var whole := body.mesh as ArrayMesh
	whole.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_RELATIVE
	var relative := AaaBodySliders.measure_moves(body, rig, ["tall_up"])
	body.mesh = AaaWardrobe.trim(whole, [hidden])
	report["relative_trim"] = relative == AaaBodySliders.measure_moves(body, rig, ["tall_up"])
	print("BUILD SLIDERS %s" % JSON.stringify(report))
	quit()


const BODY := [["hips", "", 0.2], ["chest", "hips", 0.6], ["head", "chest", 0.6]]
const COAT := [["root", "", 0.0], ["hips", "root", 0.2], ["chest", "hips", 0.6], ["tail", "hips", 0.1]]


func _grown_rig(bones: Array, tall: float) -> Skeleton3D:
	return _rig(bones.map(func(bone: Array) -> Array: return [bone[0], bone[1], bone[2] * tall]))


## The tube with the shapes that the sliders show.
func _with_shapes(tube: MeshInstance3D, tall := TALL, wide := WIDE) -> MeshInstance3D:
	var arrays := tube.mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var mesh := ArrayMesh.new()
	mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
	mesh.add_blend_shape("other")
	var shapes := [_shape_of(arrays, points)]
	for key: String in tall:
		mesh.add_blend_shape(key)
		shapes.append(_shape_of(arrays, _stretched(points, tall[key], 1.0)))
	for key: String in wide:
		mesh.add_blend_shape(key)
		shapes.append(_shape_of(arrays, _stretched(points, 1.0, wide[key])))
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, shapes)
	var paint := tube.get_surface_override_material(0)
	tube.mesh = mesh
	tube.set_surface_override_material(0, paint)
	return tube


## A body and a coat of this size, each on bones of its own, in the pose of the rig and where it is.
func _made(rig: Skeleton3D, tall: float, wide: float) -> Array[MeshInstance3D]:
	var out: Array[MeshInstance3D] = []
	for like: Array in [[BODY, 0.3, 0.0, 1.8, Color(0.85, 0.6, 0.48)], [COAT, 0.36, 0.45, 1.15, Color(0.55, 0.12, 0.1)]]:
		var own := _grown_rig(like[0], tall)
		own.transform = rig.transform
		root.add_child(own)
		var tube := _tube(own, like[1], like[2], like[3], like[4])
		var arrays := tube.mesh.surface_get_arrays(0)
		arrays[Mesh.ARRAY_VERTEX] = _stretched(arrays[Mesh.ARRAY_VERTEX], tall, wide)
		var paint := tube.get_surface_override_material(0)
		tube.mesh = ArrayMesh.new()
		tube.mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		tube.set_surface_override_material(0, paint)
		_bend(own)
		var hips := own.find_bone("hips")
		own.set_bone_pose_position(hips, own.get_bone_pose_position(hips) + Vector3(0.05, 0.0, 0.0))
		out.append(tube)
	return out


func _shape_of(arrays: Array, points: PackedVector3Array) -> Array:
	var shape := []
	shape.resize(Mesh.ARRAY_MAX)
	shape[Mesh.ARRAY_VERTEX] = points
	shape[Mesh.ARRAY_NORMAL] = arrays[Mesh.ARRAY_NORMAL]
	return shape


func _stretched(points: PackedVector3Array, tall: float, wide: float) -> PackedVector3Array:
	return Transform3D(Basis.from_scale(Vector3(wide, tall, wide)), Vector3.ZERO) * points


## How far the body and the coat are from ones that were made in that size, on bones that were made for it, in this pose.
func _compare(rig: Skeleton3D, body: MeshInstance3D, coat: Node3D, tall: float, wide: float) -> Array:
	await _frames(2)
	var out := []
	var made := _made(rig, tall, wide)
	await _frames(2)
	for pair: Array in [[body, made[0]], [coat.find_child("Tube", true, false), made[1]]]:
		out.append(_apart(_drawn_tube(pair[0], rig), _drawn_tube(pair[1], pair[1].get_parent())))
	for tube: MeshInstance3D in made:
		tube.get_parent().free()
	return out


## The vertices of a tube with its shapes and bones as they are, seen from the rig. (The engine's own way to bake a pose
## leaves out blend shapes. The pictures compare what is really drawn.)
func _drawn_tube(tube: MeshInstance3D, rig: Skeleton3D) -> PackedVector3Array:
	var binds: Array[Transform3D] = []
	for i in tube.skin.get_bind_count():
		var name := tube.skin.get_bind_name(i)
		var bone := tube.skin.get_bind_bone(i) if name == &"" else rig.find_bone(name)
		binds.append(rig.get_bone_global_pose(bone) * tube.skin.get_bind_pose(i))
	var arrays := tube.mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var shaped := points.duplicate()
	for shape in tube.get_blend_shape_count():
		var to: PackedVector3Array = tube.mesh.surface_get_blend_shape_arrays(0)[shape][Mesh.ARRAY_VERTEX]
		for i in points.size():
			shaped[i] += (to[i] - points[i]) * tube.get_blend_shape_value(shape)
	return _place(tube, rig) * _skinned(arrays, shaped, binds)


func _skinned(arrays: Array, points: PackedVector3Array, binds: Array[Transform3D]) -> PackedVector3Array:
	var out := PackedVector3Array()
	for i in points.size():
		var at := Vector3.ZERO
		for k in range(i * 4, i * 4 + 4):
			at += binds[arrays[Mesh.ARRAY_BONES][k]] * points[i] * arrays[Mesh.ARRAY_WEIGHTS][k]
		out.append(at)
	return out


## Where a part's vertices go if each is held by the bones as the body was built, in the form that its own shapes give it.
func _held(tube: MeshInstance3D, rig: Skeleton3D, form: Vector3) -> PackedVector3Array:
	var binds: Array[Transform3D] = []
	for i in tube.skin.get_bind_count():
		var bone := rig.find_bone(tube.skin.get_bind_name(i))
		binds.append(rig.get_bone_global_pose(bone) * AaaBodySliders.built_rest(rig, bone).affine_inverse())
	var arrays := tube.mesh.surface_get_arrays(0)
	return _skinned(arrays, Transform3D(Basis.from_scale(form), Vector3.ZERO) * arrays[Mesh.ARRAY_VERTEX], binds)


## Pictures of the sizes, and how many pixels tell the grown body and coat from made ones.
func _line_up(folder: String, sliders: AaaBodySliders, rig: Skeleton3D) -> void:
	_stage(rig, 4.6)
	for shape: String in TALL:
		sliders.bone_moves[shape]["head"] = [0.0, 1.4 * (TALL[shape] - 1.0), 0.0]
	for shot: Array in [["short", -1.0, 0.0], ["built", 0.0, 0.0], ["tall", 1.0, 0.0], ["wide", 0.0, 1.0]]:
		sliders.set_sliders({"tall": shot[1], "wide": shot[2]})
		await _picture(folder.path_join("%s.png" % shot[0]))
	sliders.wardrobe.worn(&"hat").visible = false
	(sliders.wardrobe.worn(&"coat").find_child("Pin", true, false) as Node3D).visible = false
	sliders.set_sliders({"tall": 1.0, "wide": 1.0})
	await _picture(folder.path_join("grown.png"))
	rig.visible = false
	var made := _made(rig, 1.25, 1.3)
	await _picture(folder.path_join("made.png"))
	for tube: MeshInstance3D in made:
		tube.get_parent().free()
	rig.visible = true
	var pictures: Array = ["grown", "made", "built"].map(func(name: String) -> Image: return Image.load_from_file(folder.path_join("%s.png" % name)))
	report["pixels"] = [_unlike(pictures[0], pictures[1]), _unlike(pictures[0], pictures[2])]


func _unlike(a: Image, b: Image, most := 0.03) -> int:
	var count := 0
	for y in a.get_height():
		for x in a.get_width():
			var by := a.get_pixel(x, y) - b.get_pixel(x, y)
			count += 1 if maxf(absf(by.r), maxf(absf(by.g), absf(by.b))) > most else 0
	return count
