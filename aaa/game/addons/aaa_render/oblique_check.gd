extends SceneTree
## Renders a mirror over a floor with a slab beneath it, three ways, and measures the reflection, for
## tests/test_oblique.py:
##
##     godot --path game --script res://addons/aaa_render/oblique_check.gd -- <out dir>
##
## (Needs a renderer.) A 4 x 4 m mirror at y = 0 reflects a blue pillar and an orange cube standing on it under a sky
## blue background, on a grey deck. A red slab lies 0.8 m below the mirror, and the deck 0.2 m, between it and the
## mirror camera. Frames: truth (the reference: the slab and deck on the layer the mirror leaves out, stock Godot's
## method), broken (no clipping at all: the mirror shows the slab's and deck's undersides) and oblique (clipped at the
## plane). Prints "BUILD OBLIQUE {json}": whether the engine has the feature and the mean
## absolute error of each frame against truth inside the mirror, per 8-bit channel.

const SIZE := Vector2i(640, 360)
const MODES := ["truth", "broken", "oblique"]

const RECEIVER := """shader_type spatial;
render_mode unshaded;
uniform sampler2D reflection_texture : hint_default_black, filter_linear, repeat_disable;
uniform mat4 reflection_view_projection;
uniform float reflection_plane_y = -1000.0;
uniform float reflection_strength = 0.0;
varying vec3 world_pos;
void vertex() { world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() {
	vec4 clip = reflection_view_projection * vec4(world_pos, 1.0);
	vec2 uv = clip.xy / clip.w * vec2(0.5, -0.5) + 0.5;
	ALBEDO = texture(reflection_texture, uv).rgb * reflection_strength;
}
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: oblique_check.gd -- <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	var images := {}
	var region := Rect2i()
	for mode: String in MODES:
		var result: Array = await _render(mode)
		images[mode] = result[0]
		region = result[1]
		(result[0] as Image).save_png(args[0].path_join(mode + ".png"))
	var stats := {"engine_has_oblique": AaaPlanarReflection.engine_has_oblique(), "region": [region.position.x, region.position.y, region.size.x, region.size.y]}
	for mode: String in ["broken", "oblique"]:
		stats[mode + "_error"] = _error(images["truth"], images[mode], region)
	print("BUILD OBLIQUE " + JSON.stringify(stats))
	quit(0)


func _unlit(colour: Color) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = colour
	return material


func _box(size: Vector3, at: Vector3, colour: Color) -> MeshInstance3D:
	var mesh := BoxMesh.new()
	mesh.size = size
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = _unlit(colour)
	instance.position = at
	return instance


## One frame of the scene in the given mode; returns [image, the mirror's pixel rect].
func _render(mode: String) -> Array:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.msaa_3d = Viewport.MSAA_DISABLED
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.08, 0.1, 0.16)
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)

	# Around the mirror: a grey deck with a striped wall behind it, so the reflection has something to show.
	var deck := Color(0.4, 0.4, 0.42)
	viewport.add_child(_box(Vector3(5.0, 0.2, 14.0), Vector3(-4.5, -0.1, 0.0), deck))
	viewport.add_child(_box(Vector3(5.0, 0.2, 14.0), Vector3(4.5, -0.1, 0.0), deck))
	viewport.add_child(_box(Vector3(4.0, 0.2, 5.0), Vector3(0.0, -0.1, -4.5), deck))
	viewport.add_child(_box(Vector3(4.0, 0.2, 5.0), Vector3(0.0, -0.1, 4.5), deck))
	for i in 8:
		var stripe := Color.from_hsv(float(i) / 8.0, 0.5, 0.9)
		viewport.add_child(_box(Vector3(1.8, 4.0, 0.2), Vector3(-6.3 + 1.8 * i, 2.0, -6.0), stripe))
	# Above the mirror: a pillar standing in it (its foot is below the plane) and a cube beside it.
	viewport.add_child(_box(Vector3(0.5, 2.0, 0.5), Vector3(-0.8, 0.2, 0.0), Color(0.1, 0.2, 0.9)))
	viewport.add_child(_box(Vector3(0.8, 0.8, 0.8), Vector3(0.9, 0.4, -0.3), Color(1.0, 0.5, 0.05)))
	# Below it: the slab the mirror camera would otherwise see first.
	viewport.add_child(_box(Vector3(4.0, 0.2, 4.0), Vector3(0.0, -0.8, 0.0), Color(0.9, 0.05, 0.05)))
	# The reference is stock Godot's method: everything under the plane on the layer the mirror leaves out (which
	# only works when that geometry is all on one layer, here by hand).
	if mode == "truth":
		for child in viewport.get_children():
			if child is MeshInstance3D and (child as MeshInstance3D).position.y < 0.0:
				(child as MeshInstance3D).layers = 1 << 19

	var shader := Shader.new()
	shader.code = RECEIVER
	var material := ShaderMaterial.new()
	material.shader = shader
	var quad := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(4.0, 4.0)
	quad.mesh = plane
	quad.material_override = material
	viewport.add_child(quad)

	var mirror := AaaPlanarReflection.new()
	mirror.materials = [material]
	mirror.strength = 1.0
	mirror.resolution_scale = 1.0
	mirror.use_oblique = mode == "oblique"
	mirror.extent = Vector2(4.0, 4.0)
	viewport.add_child(mirror)

	var camera := Camera3D.new()
	camera.fov = 55.0
	camera.position = Vector3(0.0, 2.2, 4.6)
	camera.look_at_from_position(camera.position, Vector3(0.0, 0.2, 0.0))
	viewport.add_child(camera)
	root.add_child(viewport)
	camera.current = true

	for i in 6:
		await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGB8)
	# The mirror's rect on screen: its four corners through the camera.
	var low := Vector2(1e9, 1e9)
	var high := Vector2(-1e9, -1e9)
	for x: float in [-2.0, 2.0]:
		for z: float in [-2.0, 2.0]:
			var point := camera.unproject_position(Vector3(x, 0.0, z))
			low = low.min(point)
			high = high.max(point)
	var rect := Rect2i(Vector2i(low) + Vector2i(4, 4), Vector2i(high - low) - Vector2i(8, 8)).intersection(Rect2i(Vector2i.ZERO, SIZE))
	viewport.queue_free()
	await process_frame
	return [image, rect]


## Mean absolute difference per 8-bit channel inside the rect.
func _error(truth: Image, other: Image, rect: Rect2i) -> float:
	var total := 0.0
	for y in range(rect.position.y, rect.end.y):
		for x in range(rect.position.x, rect.end.x):
			var a := truth.get_pixel(x, y)
			var b := other.get_pixel(x, y)
			total += (absf(a.r - b.r) + absf(a.g - b.g) + absf(a.b - b.b)) / 3.0
	return snappedf(total / float(rect.size.x * rect.size.y) * 255.0, 0.01)
