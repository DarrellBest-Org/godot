extends Node3D
# Balls that scatter light, in front of a shiny wall. The wall's glare must not run into them: they have to look the same with and without it.

const LIMIT := 0.02

var skin := StandardMaterial3D.new()
var shiny := StandardMaterial3D.new()


func _ready() -> void:
	get_window().size = Vector2i(480, 270)
	_build_scene()

	var failed := false
	for msaa: Viewport.MSAA in [Viewport.MSAA_DISABLED, Viewport.MSAA_4X]:
		get_viewport().msaa_3d = msaa
		shiny.specular_mode = BaseMaterial3D.SPECULAR_SCHLICK_GGX
		var with_glare: Image = await _picture("glare_%d" % msaa)
		shiny.specular_mode = BaseMaterial3D.SPECULAR_DISABLED
		var without_glare: Image = await _picture("plain_%d" % msaa)
		skin.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		skin.albedo_color = Color.MAGENTA
		var mask: Image = await _picture("mask_%d" % msaa)
		skin.shading_mode = BaseMaterial3D.SHADING_MODE_PER_PIXEL
		skin.albedo_color = Color(0.45, 0.28, 0.22)

		var pixels := 0
		var changed := 0
		var most := 0.0
		for y: int in mask.get_height():
			for x: int in mask.get_width():
				if not mask.get_pixel(x, y).is_equal_approx(Color.MAGENTA):
					continue
				pixels += 1
				var a := with_glare.get_pixel(x, y)
				var b := without_glare.get_pixel(x, y)
				var difference := maxf(absf(a.r - b.r), maxf(absf(a.g - b.g), absf(a.b - b.b)))
				most = maxf(most, difference)
				if difference > LIMIT:
					changed += 1
		print("MSAA %d: %d of %d skin pixels changed by the glare behind them, at most by %.3f" % [msaa, changed, pixels, most])
		failed = failed or pixels == 0 or changed > 0

	print("FAIL" if failed else "OK")
	get_tree().quit(1 if failed else 0)


func _build_scene() -> void:
	var camera := Camera3D.new()
	camera.position.z = 1.6
	add_child(camera)

	var sun := DirectionalLight3D.new()
	sun.light_energy = 2.0
	sun.rotation.x = -0.35
	add_child(sun)
	var fill := DirectionalLight3D.new()
	fill.rotation = Vector3(-0.1, 0.5, 0.0)
	add_child(fill)

	skin.albedo_color = Color(0.45, 0.28, 0.22)
	skin.roughness = 0.6
	skin.subsurf_scatter_enabled = true
	skin.subsurf_scatter_strength = 1.0
	skin.subsurf_scatter_skin_mode = true
	shiny.albedo_color = Color(0.1, 0.1, 0.1)
	shiny.roughness = 0.25
	shiny.metallic_specular = 1.0

	var wall := MeshInstance3D.new()
	wall.mesh = BoxMesh.new()
	wall.scale = Vector3(4.0, 4.0, 0.02)
	wall.rotation.x = -0.15
	wall.position.z = -0.03
	wall.material_override = shiny
	add_child(wall)

	var ball := SphereMesh.new()
	ball.radius = 0.12
	ball.height = 0.24
	for i: int in 5:
		var instance := MeshInstance3D.new()
		instance.mesh = ball
		instance.material_override = skin
		instance.position = Vector3(i * 0.28 - 0.56, 0.12 * (i % 2) - 0.1, 0.02)
		add_child(instance)


func _picture(picture_name: String) -> Image:
	for i: int in 6:
		await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		image.save_png(OS.get_environment("SHOTS").path_join(picture_name + ".png"))
	return image
