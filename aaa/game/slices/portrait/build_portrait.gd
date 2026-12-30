extends SceneTree
## Writes portrait.tscn: the head in head/ under a studio key and rim light and a studio sky, with the skin scattering on
## and four views for the harness.
##
##     aaa build res://slices/portrait/build_portrait.gd

const HERE := "res://slices/portrait"
## Name, field of view, camera position, what it looks at. Metres; the head's origin is between the ears.
const VIEWS := [
	["view_1_portrait", 15.0, Vector3(0.28, 0.03, 1.25), Vector3(0.0, -0.012, 0.03)],
	["view_2_close", 12.0, Vector3(0.3, 0.03, 0.9), Vector3(0.015, 0.0, 0.09)],
	["view_3_side", 13.0, Vector3(-0.95, 0.03, 0.65), Vector3(-0.01, -0.005, 0.02)],
	["view_4_eye", 6.0, Vector3(0.12, 0.05, 0.7), Vector3(0.032, 0.035, 0.09)],
]
const SKY_ENERGY := 0.45
## Position, energy, colour.
const LAMPS := {
	"Key": [Vector3(0.75, 0.55, 0.85), 1.98, Color(1.0, 0.95, 0.88)],
	"Rim": [Vector3(-0.8, 0.45, -0.75), 1.56, Color(0.85, 0.92, 1.0)],
}


func _initialize() -> void:
	var root_node := Node3D.new()
	root_node.name = "Portrait"

	var head := AaaHead.new()
	head.name = "Head"
	head.folder = HERE + "/head"
	head.hair_density = 1.0  # a close-up
	_add(root_node, head)

	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.106, 0.112, 0.119)
	environment.sky = Sky.new()
	environment.sky.radiance_size = Sky.RADIANCE_SIZE_512
	var panorama := PanoramaSkyMaterial.new()
	panorama.panorama = load(HERE + "/studio.hdr")
	# Dimmed here, not with the environment's background energy: behind a plain colour, Godot 4.7.2 applies that twice.
	panorama.energy_multiplier = SKY_ENERGY
	environment.sky.sky_material = panorama
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	environment.ssao_enabled = true
	environment.ssao_radius = 0.03
	environment.ssao_intensity = 1.0
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	var world := WorldEnvironment.new()
	world.name = "World"
	world.environment = environment
	world.compositor = Compositor.new()
	world.compositor.compositor_effects = [AaaSkinScatter.new()]
	_add(root_node, world)

	for lamp_name: String in LAMPS:
		var lamp := SpotLight3D.new()
		lamp.name = lamp_name
		lamp.light_energy = LAMPS[lamp_name][1]
		lamp.light_color = LAMPS[lamp_name][2]
		lamp.light_size = 0.08
		# 5 gives the shadow edge a lamp of that size has when path traced. The rim light would leak in at the collar.
		lamp.shadow_blur = 5.0 if lamp_name == "Key" else 1.0
		lamp.spot_range = 4.0
		lamp.spot_attenuation = 2.0
		lamp.spot_angle = 16.0
		lamp.spot_angle_attenuation = 0.1
		lamp.shadow_enabled = true
		lamp.shadow_bias = 0.01
		lamp.shadow_normal_bias = 0.2
		lamp.shadow_transmittance_bias = 0.0
		lamp.look_at_from_position(LAMPS[lamp_name][0], Vector3(0.0, -0.02, 0.02))
		_add(root_node, lamp)

	for view: Array in VIEWS:
		var camera := Camera3D.new()
		camera.name = view[0]
		camera.fov = view[1]
		camera.near = 0.05
		camera.far = 20.0
		camera.look_at_from_position(view[2], view[3])
		camera.add_to_group(&"aaa_view", true)
		camera.current = view == VIEWS[0]
		_add(root_node, camera)

	var scene := PackedScene.new()
	var failed := scene.pack(root_node)
	if failed == OK:
		failed = ResourceSaver.save(scene, HERE + "/portrait.tscn")
	root_node.free()
	print("BUILD PORTRAIT %s" % ("ok" if failed == OK else error_string(failed)))
	quit(0 if failed == OK else 1)


func _add(parent: Node, child: Node) -> void:
	parent.add_child(child)
	child.owner = parent
