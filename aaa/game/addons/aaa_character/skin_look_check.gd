extends "body_sliders_check.gd"
## Changes one of two people from the same scene in every way the add-on has, for tests/test_skin_look.py: the other must
## stay as it was. Also compares skin given a tone with skin painted in it.
##
##     godot --path game --script res://addons/aaa_character/skin_look_check.gd [-- <folder for pictures>]
##
## Prints "BUILD LOOK {json}"; with "refuse" as argument it gives a setting that no skin has.

const LIGHT := Color(0.86, 0.68, 0.58)
const DARK := Color(0.42, 0.27, 0.2)


func _run() -> void:
	var refuse := OS.get_cmdline_user_args().has("refuse")
	var folder := "" if refuse or OS.get_cmdline_user_args().is_empty() else OS.get_cmdline_user_args()[0]
	var middle := Skeleton3D.new()
	root.add_child(middle)
	_stage(middle, 4.6)
	root.size = Vector2i(720, 640)

	var person := _packed(_person(LIGHT))
	var coat := _packed(_dressing())
	var one := _dress(person, coat, -0.55)
	var other := _dress(person, coat, 0.55)
	var sources: Array[Material] = [one.body.mesh.surface_get_material(0), one.gloves]
	if refuse:
		one.look.settings = {"shoe_size": 43}
		quit()
		return
	report["shared"] = one.source == other.source and one.skin == other.skin and one.body.mesh.surface_get_material(0) == other.body.mesh.surface_get_material(0)
	var before := await _seen_of(other, one)
	var first := await _seen_of(one, other)
	if folder != "":
		await _picture(folder.path_join("two_before.png"))

	one.look.tone = DARK
	one.look.settings = {"roughness": 0.9}
	one.sliders.set_sliders({"tall": 1.0, "wide": 0.6})
	one.rig.set_bone_pose_rotation(one.rig.find_bone("chest"), Quaternion(Vector3.BACK, 0.2))
	if folder != "":
		await _picture(folder.path_join("two_after.png"))
	report["one_changed"] = _unlike(first[-1], (await _seen_of(one, other))[-1])
	report["other"] = _difference(before, await _seen_of(other, one))
	var worn: Node3D = one.wardrobe.take_off(&"coat")
	one.sliders.set_slider("tall", -1.0)
	report["other_after_undressing"] = _difference(before, await _seen_of(other, one))
	report["source_untouched"] = sources.all(func(m: BaseMaterial3D) -> bool: return m.albedo_color == Color.WHITE and is_equal_approx(m.roughness, 1.0))
	var glove := worn.find_child("Tube", true, false) as MeshInstance3D
	report["given_back"] = glove.get_surface_override_material(0) == one.gloves

	# Put on again and with the first tone and shape, it is as it was: nothing adds up.
	one.look.settings = {}
	one.look.tone = Color(0.6, 0.5, 0.4)
	one.look.tone = LIGHT
	one.sliders.set_sliders({"tall": 0.0, "wide": 0.0})
	_bend(one.rig)
	one.wardrobe.wear(&"coat", worn, one.hides)
	_bend(one.rig)
	report["back"] = _difference(first, await _seen_of(one, other))
	report["glove_too"] = glove.get_surface_override_material(0) != one.gloves

	# A tone against the same skin painted in it.
	one.look.tone = DARK
	var toned: Array = await _seen_of(one, other)
	one.rig.visible = false
	var painted := _dress(_packed(_person(DARK)), _packed(_dressing(DARK)), -0.55)
	painted.look.painted = DARK
	painted.look.tone = DARK
	var made: Array = await _seen_of(painted, other)
	report["against_painted"] = [_unlike(toned[-1], made[-1]), _unlike(first[-1], made[-1])]

	var shader := ShaderMaterial.new()
	shader.shader = load("res://addons/aaa_character/shaders/skin.gdshader")
	shader.set_shader_parameter("albedo_tint", Color(0.5, 0.5, 0.5))
	painted.body.set_surface_override_material(0, shader)
	painted.look.painted = LIGHT
	painted.look.materials = PackedStringArray()
	painted.look.settings = {"profile": 1, "oil": 0.4}
	var ours := painted.body.get_surface_override_material(0) as ShaderMaterial
	var want := Color(0.5, 0.5, 0.5).srgb_to_linear() * DARK.srgb_to_linear() / LIGHT.srgb_to_linear()
	var got: Color = ours.get_shader_parameter("albedo_tint").srgb_to_linear()
	report["own_shader"] = [ours != shader, ours.get_shader_parameter("profile"), ours.get_shader_parameter("oil"), maxf(absf(got.r - want.r), maxf(absf(got.g - want.g), absf(got.b - want.b)))]
	report["made_head"] = _head(one)
	var part := MeshInstance3D.new()
	part.mesh = SphereMesh.new()
	var shared := _skin(LIGHT)
	part.material_override = shared
	one.look.tone = DARK
	one.wardrobe.wear(&"override", part)
	var showing := part.get_active_material(0) as StandardMaterial3D
	report["override_toned"] = showing != shared and showing.albedo_color.r < 0.6 and shared.albedo_color == Color.WHITE
	one.wardrobe.take_off(&"override")
	report["override_back"] = part.material_override == shared
	part.free()
	print("BUILD LOOK %s" % JSON.stringify(report))
	quit()


func _packed(top: Node) -> PackedScene:
	for node in top.find_children("*", "", true, false):
		node.owner = top
	var scene := PackedScene.new()
	scene.pack(top)
	top.free()
	return scene


## Skin with freckles, painted in a tone.
func _skin(painted: Color) -> StandardMaterial3D:
	var image := Image.create(8, 8, false, Image.FORMAT_RGB8)
	for y in 8:
		for x in 8:
			var linear := painted.srgb_to_linear() * (0.45 if (x * 3 + y * 5) % 11 == 0 else 1.0)
			image.set_pixel(x, y, linear.linear_to_srgb())
	var skin := StandardMaterial3D.new()
	skin.resource_name = "skin"
	skin.albedo_texture = ImageTexture.create_from_image(image)
	skin.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
	skin.uv1_triplanar = true
	skin.uv1_triplanar_sharpness = 50.0
	skin.uv1_scale = Vector3.ONE * 2.0
	return skin


func _person(painted: Color) -> Node3D:
	var top := Node3D.new()
	var rig := _grown_rig(BODY, 1.0)
	top.add_child(rig)
	var body := _with_shapes(_tube(rig, 0.3, 0.0, 1.8, Color.WHITE))
	body.set_surface_override_material(0, null)
	body.mesh.surface_set_material(0, _skin(painted))
	return top


## A coat with the bare skin below it, which takes the place of the body's own there.
func _dressing(painted := LIGHT) -> Node3D:
	var coat := _coat()
	var rig: Node3D = coat.find_child("Skeleton3D", true, false)
	_with_shapes(rig.find_child("Tube", true, false)).name = "Cloth"
	var bare := _with_shapes(_tube(rig, 0.3, 0.0, 0.55, Color.WHITE, false))
	bare.set_surface_override_material(0, _skin(painted))
	return coat


func _dress(person: PackedScene, dressing: PackedScene, x: float) -> Dictionary:
	var top: Node3D = person.instantiate()
	top.position.x = x
	root.add_child(top)
	var rig: Skeleton3D = top.get_child(0)
	var body: MeshInstance3D = rig.get_child(0)
	var out := {"rig": rig, "body": body, "source": body.mesh, "skin": body.skin}
	var hidden := PackedByteArray()
	for v: Vector3 in body.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
		hidden.append(1 if v.y < 1.1 else 0)
	var hides: Array[PackedByteArray] = [hidden]
	out.hides = hides
	out.wardrobe = AaaWardrobe.new()
	out.wardrobe.skeleton = rig
	out.wardrobe.body = body
	out.sliders = AaaBodySliders.new()
	out.sliders.skeleton = rig
	out.sliders.wardrobe = out.wardrobe
	out.sliders.sliders = {"tall": ["tall_down", "tall_up"], "wide": ["", "wide_up"]}
	for shape: String in TALL:
		out.sliders.bone_moves[shape] = {"hips": [0.0, 0.2 * (TALL[shape] - 1.0), 0.0], "chest": [0.0, 0.8 * (TALL[shape] - 1.0), 0.0]}
	out.look = AaaSkinLook.new()
	out.look.character = top
	out.look.wardrobe = out.wardrobe
	out.look.materials = PackedStringArray(["skin"])
	out.look.painted = LIGHT
	out.look.tone = LIGHT
	for node: Node in [out.wardrobe, out.sliders, out.look]:
		top.add_child(node)
	var coat: Node3D = dressing.instantiate()
	out.coat = coat
	out.gloves = coat.find_child("Tube", true, false).get_surface_override_material(0)
	out.wardrobe.wear(&"coat", coat, hides)
	_bend(rig)
	return out


## Where a person's vertices are, what is drawn of the body, and a picture without the other person.
func _seen_of(who: Dictionary, hide: Dictionary) -> Array:
	var shown: bool = hide.rig.visible
	hide.rig.visible = false
	await _frames(4)
	await RenderingServer.frame_post_draw
	var picture := root.get_texture().get_image()
	hide.rig.visible = shown
	var points := _drawn_tube(who.body, who.rig)
	if who.wardrobe.worn(&"coat") != null:
		for tube: String in ["Cloth", "Tube"]:
			points.append_array(_drawn_tube(who.coat.find_child(tube, true, false), who.rig))
	return [points, _triangles(who.body.mesh), picture]


func _difference(a: Array, b: Array) -> Array:
	return [_apart(a[0], b[0]), a[1] == b[1], _unlike(a[2], b[2], 0.0)]


## A head has materials of its own, which its face rig goes on driving: they must stay the same ones.
func _head(one: Dictionary) -> Array:
	var head := AaaHead.new()
	one.rig.add_child(head)
	# AaaHead rebuilds on ready. Add its generated model afterwards, as rebuild does.
	var model := Node3D.new()
	model.set_meta(&"aaa_head", true)
	head.add_child(model, false, Node.INTERNAL_MODE_FRONT)
	var face := MeshInstance3D.new()
	face.mesh = SphereMesh.new()
	var material := ShaderMaterial.new()
	material.shader = load("res://addons/aaa_character/shaders/skin.gdshader")
	face.set_surface_override_material(0, material)
	model.add_child(face)
	var ordinary := MeshInstance3D.new()
	var shared := _skin(LIGHT)
	ordinary.mesh = SphereMesh.new()
	ordinary.mesh.material = shared
	head.add_child(ordinary)
	one.look.apply()
	report["head_isolated"] = ordinary.get_active_material(0) != shared and shared.albedo_color == Color.WHITE
	var toned: Color = material.get_shader_parameter("albedo_tint")
	one.look.apply()
	var again: Color = material.get_shader_parameter("albedo_tint")
	one.look.tone = LIGHT
	return [face.get_surface_override_material(0) == material, toned.r < 0.6, toned == again, (material.get_shader_parameter("albedo_tint") as Color).is_equal_approx(Color.WHITE)]
