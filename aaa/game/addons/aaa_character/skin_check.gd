extends SceneTree
## Renders AaaSkinScatter's test frames for tests/test_character.py to measure:
##
##     godot --path game --script res://addons/aaa_character/skin_check.gd -- <out dir>
##
## (Needs a renderer: compositor effects do not run headless.) The scene is a wall lit on its right half only, seen
## straight on by a perspective camera, PIXELS_PER_MM pixels to a millimetre, marked as skin the way skin.gdshader does.
## Its light is emission, so the edge is perfectly sharp before scattering. Frames (raw RGBA 32-bit floats, linear): "edge" (profile 0 on), "texture" (the same with a checker albedo), "hues" (a checker of two colours as bright as each other), "step" (the right half 3 cm nearer: the light
## must not cross the gap), "plain" (not marked as skin: the sharp edge), "far" (twice as far away through a lens twice as long).
## Then a cone of skin with the sun behind it, 1 mm thick at the top and 6 cm at the bottom, "stray" with the sun as Godot
## makes it and "fitted" after AaaSkinScatter.fit_lights.
## Prints "BUILD SKIN {json}" with the file names.

const SIZE := Vector2i(384, 64)
const PIXELS_PER_MM := 16.0
const CONE := 256  # pixels, over the whole height of the cone

const WALL := """shader_type spatial;
render_mode sss_mode_skin, ambient_light_disabled;
uniform float skin = 1.0;
uniform float checker = 0.0;
uniform float hues = 0.0;
varying vec3 at;
void vertex() { at = VERTEX; }
void fragment() {
	float tile = mod(floor(at.x * 1000.0 + 100.0) + floor(at.y * 1000.0 + 100.0), 2.0);
	float albedo = mix(0.5, mix(0.25, 0.75, tile), checker);
	ALBEDO = vec3(0.0);
	SPECULAR = 0.0;
	vec3 colour = mix(vec3(albedo), mix(vec3(0.4, 0.5297, 0.5), vec3(0.7, 0.4607, 0.3), tile), hues);  // both of luminance 0.5
	EMISSION = step(0.0, at.x) * colour;
	SSS_STRENGTH = -skin * (4.0 + albedo);
}
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: skin_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


func _wall(material: Material, from: float, to: float, z: float) -> MeshInstance3D:
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	tool.set_normal(Vector3.BACK)
	for corner: Vector2 in [Vector2(from, -1), Vector2(from, 1), Vector2(to, 1), Vector2(from, -1), Vector2(to, 1), Vector2(to, -1)]:
		tool.add_vertex(Vector3(corner.x, corner.y, z))
	var wall := MeshInstance3D.new()
	wall.mesh = tool.commit()
	wall.material_override = material
	return wall


func _render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.use_hdr_2d = true
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	viewport.add_child(world)
	var material := ShaderMaterial.new()
	material.shader = Shader.new()
	material.shader.code = WALL
	var left := _wall(material, -1.0, 0.0, 0.0)
	var right := _wall(material, 0.0, 1.0, 0.0)
	viewport.add_child(left)
	viewport.add_child(right)
	var camera := Camera3D.new()
	viewport.add_child(camera)
	root.add_child(viewport)
	var scatter := AaaSkinScatter.new()
	scatter.samples = 128
	var compositor := Compositor.new()
	compositor.compositor_effects = [scatter]

	var files := []
	for frame: String in ["edge", "texture", "hues", "step", "plain", "far"]:
		var distance := 0.2 if frame == "far" else 0.1
		camera.position = Vector3(0.0, 0.0, distance)
		camera.fov = rad_to_deg(2.0 * atan(SIZE.y / PIXELS_PER_MM * 0.001 * 0.5 / distance))
		camera.compositor = compositor
		right.position.z = 0.03 if frame == "step" else 0.0
		material.set_shader_parameter(&"skin", 0.0 if frame == "plain" else 1.0)
		material.set_shader_parameter(&"checker", 1.0 if frame == "texture" else 0.0)
		material.set_shader_parameter(&"hues", 1.0 if frame == "hues" else 0.0)
		for i in 4:
			await RenderingServer.frame_post_draw
		var image := viewport.get_texture().get_image()
		image.convert(Image.FORMAT_RGBAF)
		var file := "%s.f32" % frame
		var writer := FileAccess.open(out_dir.path_join(file), FileAccess.WRITE)
		if writer == null:
			return 1
		writer.store_buffer(image.get_data())
		files.append(file)
	root.remove_child(viewport)
	viewport.free()
	var fitted := await _cone(out_dir)
	if fitted < 0:
		return 1
	print("BUILD SKIN %s" % JSON.stringify({"files": files, "cone": CONE, "fitted": fitted, "size": [SIZE.x, SIZE.y], "pixels_per_mm": PIXELS_PER_MM, "profile_mm": [
		scatter.profiles[0].r, scatter.profiles[0].g, scatter.profiles[0].b]}))
	return 0


## Returns how many lights were fitted, the second time included, or -1.
func _cone(out_dir: String) -> int:
	var viewport := SubViewport.new()
	viewport.size = Vector2i(CONE, CONE)
	viewport.use_hdr_2d = true
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	viewport.add_child(world)
	var cone := MeshInstance3D.new()
	var shape := CylinderMesh.new()
	shape.top_radius = 0.0005
	shape.bottom_radius = 0.03
	shape.height = 0.2
	cone.mesh = shape
	var skin := ShaderMaterial.new()
	skin.shader = preload("shaders/skin.gdshader")
	cone.material_override = skin
	viewport.add_child(cone)
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 2.0
	sun.rotation = Vector3(0.0, PI, 0.0)  # towards the camera
	viewport.add_child(sun)
	var camera := Camera3D.new()
	camera.position = Vector3(0.0, 0.0, 0.6)
	camera.fov = rad_to_deg(2.0 * atan(0.1 / camera.position.z))
	camera.compositor = Compositor.new()
	camera.compositor.compositor_effects = [AaaSkinScatter.new()]
	viewport.add_child(camera)
	root.add_child(viewport)
	var fitted := 0
	for frame: String in ["stray", "fitted"]:
		if frame == "fitted":
			fitted = AaaSkinScatter.fit_lights(viewport) + AaaSkinScatter.fit_lights(viewport)
		for i in 4:
			await RenderingServer.frame_post_draw
		var image := viewport.get_texture().get_image()
		image.convert(Image.FORMAT_RGBAF)
		var writer := FileAccess.open(out_dir.path_join(frame + ".f32"), FileAccess.WRITE)
		if writer == null:
			return -1
		writer.store_buffer(image.get_data())
	return fitted
