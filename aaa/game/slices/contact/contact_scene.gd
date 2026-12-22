class_name ContactScene
extends Node3D
## The contact-shadow test scene, built in code: a box on a floor, a stair of thin slats, a pile of small stones, and a
## capsule of a person's height on two feet, under a low sun with the pool's own shadow settings. contact_check.gd
## renders it; open contact.tscn to look at it.

## A low sun, 27 degrees up, from behind the props and to the left, so shadows fall right and forward.
const TO_SUN := Vector3(-0.8, 0.52, -0.6)
## Near: 3.9 m from the props, all in the first cascade. view_from() steps back and zooms in to frame them the same.
const CAMERA_AT := Vector3(0.2, 1.7, 3.6)
const CAMERA_LOOK := Vector3(0.2, 0.15, 0.0)
const CAMERA_FOV := 50.0
const AMBIENT := 0.35

## Places where a prop meets the floor, on the side its shadow falls: name -> [centre on the floor, half size (m)].
const CONTACTS: Dictionary[String, Array] = {
	"box": [Vector3(-1.22, 0.0, 0.25), Vector2(0.17, 0.2)],
	"slats": [Vector3(-0.2, 0.05, 0.12), Vector2(0.3, 0.25)],
	"stones": [Vector3(0.95, 0.0, 0.1), Vector2(0.35, 0.3)],
	"feet": [Vector3(1.95, 0.0, 0.1), Vector2(0.3, 0.25)],
}
## Floor in full sun, away from every prop and shadow.
const OPEN_FLOOR := [Vector3(0.0, 0.0, 1.5), Vector2(1.0, 0.25)]

var sun: DirectionalLight3D
var environment: Environment
var camera: Camera3D
var props: Array[MeshInstance3D] = []


func _init() -> void:
	environment = Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.3, 0.4, 0.5)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.75, 0.87, 1.0)
	environment.ambient_light_energy = AMBIENT
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	add_child(world)

	sun = DirectionalLight3D.new()
	sun.basis = Basis.looking_at(-TO_SUN.normalized())
	sun.light_color = Color(1.0, 0.9, 0.78)
	sun.light_energy = 2.2
	sun.light_angular_distance = 0.8
	sun.shadow_enabled = true
	sun.shadow_bias = 0.04
	sun.shadow_normal_bias = 1.2
	sun.shadow_blur = 1.2
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun.directional_shadow_max_distance = 45.0
	add_child(sun)

	camera = Camera3D.new()
	add_child(camera)
	view_from(1.0)

	var floor_mesh := BoxMesh.new()
	floor_mesh.size = Vector3(16.0, 0.2, 16.0)
	_put(floor_mesh, Vector3(0.0, -0.1, 0.0), 0.5)
	props.clear()

	var box := BoxMesh.new()
	box.size = Vector3(0.5, 0.45, 0.5)
	_put(box, Vector3(-1.65, 0.225, 0.1), 0.6)

	# Six slats, each a 2 cm lip over the one below: tile edges, stair nosings.
	for i in 6:
		var slat := BoxMesh.new()
		slat.size = Vector3(0.6 - i * 0.08, 0.02, 0.5 - i * 0.07)
		_put(slat, Vector3(-0.35, 0.01 + i * 0.02, 0.0), 0.7)

	var random := RandomNumberGenerator.new()
	random.seed = 5
	for i in 34:
		var stone := SphereMesh.new()
		var radius := random.randf_range(0.015, 0.06)
		stone.radius = radius
		stone.height = radius * 2.0
		stone.radial_segments = 7
		stone.rings = 4
		var spread := random.randf_range(0.0, 0.3)
		var turn := random.randf_range(0.0, TAU)
		var node := _put(stone, Vector3(0.9 + cos(turn) * spread, radius * 0.55, sin(turn) * spread), 0.45)
		node.rotation = Vector3(random.randf() * TAU, random.randf() * TAU, 0.0)
		node.scale = Vector3(1.0, 0.75, 1.2)

	var body := CapsuleMesh.new()
	body.radius = 0.22
	body.height = 1.65
	_put(body, Vector3(1.85, 0.07 + 0.825, 0.0), 0.6)
	for side: float in [-0.12, 0.12]:
		var foot := BoxMesh.new()
		foot.size = Vector3(0.1, 0.08, 0.27)
		_put(foot, Vector3(1.85 + side, 0.04, 0.05), 0.25)


## Puts the camera `times` as far from the props, with the lens that keeps them as big in the frame.
func view_from(times: float) -> void:
	camera.fov = rad_to_deg(2.0 * atan(tan(deg_to_rad(CAMERA_FOV * 0.5)) / times))
	camera.look_at_from_position(CAMERA_LOOK + (CAMERA_AT - CAMERA_LOOK) * times, CAMERA_LOOK)


func _put(mesh: Mesh, at: Vector3, grey: float) -> MeshInstance3D:
	var material := StandardMaterial3D.new()
	# `grey` is linear, so a surface's light can be worked out by hand.
	material.albedo_color = Color(grey, grey, grey).linear_to_srgb()
	material.roughness = 1.0
	material.metallic_specular = 0.0
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = material
	node.position = at
	add_child(node)
	props.append(node)
	return node


## A floor patch ([centre, half size]) as a rectangle of pixels inside a frame `size` wide.
func pixels_of(patch: Array, size: Vector2i) -> Rect2i:
	var to_view := camera.transform.affine_inverse()
	var focal := size.y * 0.5 / tan(deg_to_rad(camera.fov * 0.5))
	var result := Rect2()
	for i in 4:
		var corner: Vector3 = patch[0]
		corner.x += patch[1].x * (1.0 if i & 1 else -1.0)
		corner.z += patch[1].y * (1.0 if i & 2 else -1.0)
		var seen := to_view * corner
		var at := Vector2(size) * 0.5 + Vector2(seen.x, -seen.y) / -seen.z * focal
		result = Rect2(at, Vector2.ZERO) if i == 0 else result.expand(at)
	return Rect2i(result).intersection(Rect2i(Vector2i.ZERO, size))
