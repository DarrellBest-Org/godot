extends SceneTree
## Renders wetness.gdshaderinc on a flat floor whose water level rises along X, and measures it, for tests/test_wetness.py:
##
##     godot --path game --script res://addons/aaa_water/wetness_check.gd -- <out dir>
##
## (Needs a renderer.) A 4 x 2 m floor with a 2 mm deep joint every 0.25 m; the map's clearance goes from -24 mm
## at x = -2 through 0 at x = 1 to +8 mm at x = 2. A red wall stands behind it and an AaaPlanarReflection mirrors it. Prints
## "BUILD WETNESS {json}": the red the floor adds by reflection where it is dry and where it is flooded (scene linear),
## the exact Fresnel reflectance there, the sheet on glaze and in joints just above the water level, the albedo's
## share left when wet, the reflection an orthographic view gets (none), what is left of all that at strength 0, and how AaaFloatingDebris places its pieces.

const SIZE := Vector2i(640, 360)
const CAMERA := Vector3(0.0, 1.2, 3.0)
const WALL := 0.8

const FLOOR := """shader_type spatial;
render_mode ambient_light_disabled;
#include "res://addons/aaa_water/shaders/wetness.gdshaderinc"
uniform int show = 0;
varying vec3 world_pos;
void vertex() { world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() {
	vec2 cell = abs(fract(world_pos.xz * 4.0) - 0.5) * 0.25;
	float joint = step(0.115, max(cell.x, cell.y));
	Wet wet = wet_at(world_pos, vec3(0.0, 1.0, 0.0), -0.002 * joint);
	vec3 albedo = vec3(0.5);
	float rough = 0.5;
	wet_apply(wet, world_pos, joint, albedo, rough);
	WetShade shade = wet_shade(wet, world_pos, NORMAL, VIEW, INV_VIEW_MATRIX, PROJECTION_MATRIX, joint, rough);
	ALBEDO = vec3(0.0);
	SPECULAR = 0.0;
	EMISSION = show == 0 ? shade.emission : show == 1 ? vec3(wet.sheet, joint, wet.damp) : albedo;
}
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: wetness_check.gd -- <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	var frames := {}
	for shot: Array in [["reflection", 0, 1.0, false], ["fields", 1, 1.0, false], ["albedo", 2, 1.0, false],
			["albedo_off", 2, 0.0, false], ["reflection_off", 0, 0.0, false], ["reflection_flat", 0, 1.0, true]]:
		frames[shot[0]] = await _render(shot[1], shot[2], shot[3])
		(frames[shot[0]][0] as Image).save_png(args[0].path_join(shot[0] + ".png"))
	var camera: Camera3D = frames["reflection"][1]
	var flat: Camera3D = frames["reflection_flat"][1]
	var stats := {
		"orthographic_reflection": _mean(frames["reflection_flat"][0], flat, 1.2, 1.7).r,
		"dry_reflection": _mean(frames["reflection"][0], camera, -1.95, -1.6).r,
		"flooded_reflection": _mean(frames["reflection"][0], camera, 1.2, 1.7).r,
		"flooded_fresnel": _fresnel(Vector3(1.45, 0.0, 0.0)) * WALL,
		"off_reflection": _mean(frames["reflection_off"][0], camera, -1.9, 1.9).r,
		"dry_albedo": _mean(frames["albedo"][0], camera, -1.95, -1.8).r,
		"flooded_albedo": _mean(frames["albedo"][0], camera, 1.2, 1.7).r,
		"off_albedo": _mean(frames["albedo_off"][0], camera, -1.9, 1.9).r,
	}
	stats.merge(_joints(frames["fields"][0], camera))
	stats.merge(_floating())
	print("BUILD WETNESS " + JSON.stringify(stats))
	quit(0)


## Schlick's reflectance of still water seen from the camera at a point of the floor.
func _fresnel(at: Vector3) -> float:
	var facing := (CAMERA - at).normalized().y
	return 0.02 + 0.98 * pow(1.0 - facing, 5.0)


## Mean linear colour over a strip of the floor.
func _mean(image: Image, camera: Camera3D, from_x: float, to_x: float) -> Color:
	var sum := Color(0, 0, 0)
	var count := 0
	for i in 60:
		for k in 21:
			var pixel := Vector2i(camera.unproject_position(Vector3(lerpf(from_x, to_x, i / 59.0), 0.0, -0.3 + 0.03 * k)))
			sum += image.get_pixelv(pixel).srgb_to_linear()
			count += 1
	return sum / count


## Mean sheet on glaze and in joints where the water level is 0.6 to 1.6 mm below the glaze.
func _joints(image: Image, camera: Camera3D) -> Dictionary:
	var glaze := Vector2.ZERO
	var joint := Vector2.ZERO
	for i in 100:
		for k in 80:
			var at := Vector3(lerpf(0.8, 0.925, i / 99.0), 0.0, -0.4 + 0.01 * k)
			var pixel := image.get_pixelv(Vector2i(camera.unproject_position(at))).srgb_to_linear()
			if pixel.g > 0.99:
				joint += Vector2(pixel.r, 1.0)
			elif pixel.g < 0.01:
				glaze += Vector2(pixel.r, 1.0)
	return {"glaze_sheet": glaze.x / maxf(glaze.y, 1.0), "joint_sheet": joint.x / maxf(joint.y, 1.0), "joint_pixels": joint.y}


## Floating pieces on the same ramp: how many, the least water under any of them, whether a second build matches.
func _floating() -> Dictionary:
	var map := AaaWetnessMap.new()
	map.size = Vector2(4.0, 2.0)
	map.cell = 4.0 / 256.0
	map.map = _ramp()
	root.add_child(map)
	var debris := AaaFloatingDebris.new()
	debris.density = 60.0
	var placed := debris.place(map)
	var least := INF
	var shore := 0
	for piece in placed:
		var depth := map.clearance_at(piece.origin)
		least = minf(least, depth)
		shore += int(depth < AaaFloatingDebris.SHORE_DEPTH)
	var stats := {
		"floating": placed.size(), "floating_least_depth": least, "floating_repeats": debris.place(map) == placed,
		"floating_shore_share": float(shore) / maxf(placed.size(), 1.0),
	}
	debris.free()
	map.queue_free()
	return stats


func _render(show: int, strength: float, orthographic: bool) -> Array:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)

	var red := StandardMaterial3D.new()
	red.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	red.albedo_color = Color(WALL, 0.0, 0.0).linear_to_srgb()
	viewport.add_child(_quad(Vector2(30.0, 12.0), Vector3(0.0, 0.0, -2.0), Vector3.ZERO, red))

	var material := ShaderMaterial.new()
	material.shader = Shader.new()
	material.shader.code = FLOOR
	material.set_shader_parameter(&"show", show)
	material.set_shader_parameter(&"wet_drips", 0.0)
	material.set_shader_parameter(&"wet_dust_film", 0.0)
	material.set_shader_parameter(&"wet_mud", 0.0)
	var receiving := _quad(Vector2(4.0, 2.0), Vector3.ZERO, Vector3(-90.0, 0.0, 0.0), material)
	receiving.layers = 1 << 19
	viewport.add_child(receiving)

	var map := AaaWetnessMap.new()
	map.size = Vector2(4.0, 2.0)
	map.cell = 4.0 / 256.0
	map.strength = strength
	map.materials = [material]
	map.map = _ramp()
	viewport.add_child(map)
	var mirror := AaaPlanarReflection.new()
	mirror.materials = [material]
	mirror.extent = Vector2(4.0, 2.0)
	mirror.resolution_scale = 1.0
	viewport.add_child(mirror)

	var camera := Camera3D.new()
	viewport.add_child(camera)
	root.add_child(viewport)
	camera.look_at_from_position(CAMERA, Vector3.ZERO)
	_set_lens(camera, orthographic)
	camera.make_current()
	for i in 6:
		await process_frame
	await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	var kept := Camera3D.new()  # a camera that outlives the viewport, to project points with
	var frame := SubViewport.new()
	frame.size = SIZE
	frame.render_target_update_mode = SubViewport.UPDATE_DISABLED
	frame.add_child(kept)
	root.add_child(frame)
	kept.look_at_from_position(CAMERA, Vector3.ZERO)
	_set_lens(kept, orthographic)
	viewport.queue_free()
	await process_frame
	return [image, kept]


func _set_lens(camera: Camera3D, orthographic: bool) -> void:
	if orthographic:
		camera.set_orthogonal(2.6, 0.05, 100.0)
	else:
		camera.fov = 60.0


func _quad(size: Vector2, at: Vector3, turned: Vector3, material: Material) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	var mesh := QuadMesh.new()
	mesh.size = size
	instance.mesh = mesh
	instance.material_override = material
	instance.position = at
	instance.rotation_degrees = turned
	return instance


## Clearance rising from -24 to +8 mm along X, no rain, no silt.
func _ramp() -> ImageTexture:
	var image := Image.create(256, 128, false, Image.FORMAT_RGBA8)
	for x in 256:
		var clearance := lerpf(-0.024, 0.008, (x + 0.5) / 256.0)
		var fine := clampf(inverse_lerp(AaaWetnessMap.FINE_MIN, AaaWetnessMap.FINE_MAX, clearance), 0.0, 1.0)
		var coarse := inverse_lerp(AaaWetnessMap.COARSE_MIN, AaaWetnessMap.COARSE_MAX, clearance)
		for z in 128:
			image.set_pixel(x, z, Color(fine, coarse, 0.0, 0.0))
	return ImageTexture.create_from_image(image)
