@tool
extends Node3D
## The depth of field test scene (P5): things at known distances in front of a camera at the origin looking down -Z,
## one group per case, all unshaded so a pixel's value is known. Laid out for an 85 mm lens on a 24 mm high sensor,
## focused at 2 m (dof.tscn, where it can be looked at; dof_check.gd measures it).
##
## ramp: seven textured cards from 1.2 m to 12 m, two spheres and a patterned wall at 30 m. lamps: small bright spheres
## from 1.2 m to 30 m before a dark wall. bar: a thin dark bar in focus before an even wall at 30 m, four times
## brighter than white card (so any light or dark beside the bar is a halo), and a card in focus. near: a thin
## bright bar at 1.2 m before a card in focus. ground: a floor that runs from in front of the focus to far behind it.

const CASES: PackedStringArray = ["ramp", "lamps", "bar", "near", "ground"]
const FOCUS := 2.0
const FOCAL_MM := 85.0
const SENSOR_MM := 24.0
const CARDS: PackedFloat32Array = [1.2, 1.5, 1.8, 2.0, 2.5, 4.0, 12.0]
const LAMPS: PackedFloat32Array = [1.2, 1.4, 1.6, 2.5, 3.0, 4.0, 8.0, 30.0]
const LAMP_LIGHT := 400.0  # linear
const LAMP_PIXELS := 4.0  # across, in a frame 360 pixels tall
const WALL := 30.0

@export_enum("ramp", "lamps", "bar", "near", "ground") var case := "ramp":
	set(value):
		case = value
		for child in get_children():
			if child.name in CASES:
				child.visible = child.name == case


## Vertical field of view of the lens at that focus, in degrees.
static func field_of_view() -> float:
	var image_mm := 1.0 / (1.0 / FOCAL_MM - 1.0 / (FOCUS * 1000.0))
	return rad_to_deg(2.0 * atan(SENSOR_MM * 0.5 / image_mm))


## Height of the view at 1 m, in metres.
static func view_height() -> float:
	return 2.0 * tan(deg_to_rad(field_of_view()) * 0.5)


## Where lamp `i` is in the frame: x and y from -1 to 1 (y up).
static func lamp_at(i: int) -> Vector2:
	return Vector2(-0.72 + 0.48 * (i % 4), 0.45 if i < 4 else -0.45)


func _ready() -> void:
	var fine := _texture(1, 0.1, 0.95, 260, Vector2i(6, 60))
	var coarse := _texture(2, 0.05, 0.6, 220, Vector2i(20, 160))
	var group := _group("ramp")
	_put(group, _quad(Vector2(2.4, 1.4), coarse), Vector2.ZERO, WALL)
	for i in CARDS.size():
		var x := -0.84 + 0.28 * i
		_put(group, _quad(Vector2(0.24, 0.8), fine), Vector2(x, 0.12 if i % 2 else -0.12), CARDS[i])
	_put(group, _sphere(0.12, Color(0.9, 0.35, 0.1)), Vector2(-0.42, -0.82), 1.6)
	_put(group, _sphere(0.12, Color(0.1, 0.5, 0.9)), Vector2(0.42, 0.82), 6.0)

	group = _group("lamps")
	_put(group, _quad(Vector2(2.6, 1.5), _flat(0.15)), Vector2.ZERO, WALL + 1.0)
	for i in LAMPS.size():
		_put(group, _sphere(LAMP_PIXELS / 360.0, Color(LAMP_LIGHT, LAMP_LIGHT, LAMP_LIGHT)), lamp_at(i), LAMPS[i])

	group = _group("bar")
	_put(group, _quad(Vector2(2.6, 1.5), coarse, 4.0), Vector2.ZERO, WALL)
	_put(group, _quad(Vector2(0.6, 0.9), _flat(0.8), 4.0), Vector2(-0.3, 0.0), WALL - 0.1)
	_put(group, _quad(Vector2(0.04, 0.7), _flat(0.2)), Vector2(-0.3, 0.0), FOCUS, "bar")
	_put(group, _quad(Vector2(0.4, 0.5), fine), Vector2(0.4, 0.0), FOCUS, "card")

	group = _group("near")
	_put(group, _quad(Vector2(2.6, 1.5), fine, 1.0, 2.0), Vector2.ZERO, FOCUS)
	_put(group, _quad(Vector2(0.06, 0.7), _flat(0.9)), Vector2(-0.4, 0.0), 1.2, "bar")
	_put(group, _quad(Vector2(0.5, 0.6), coarse), Vector2(0.4, 0.0), 1.4, "card")

	group = _group("ground")
	_put(group, _quad(Vector2(2.6, 1.5), _flat(0.4)), Vector2.ZERO, WALL)
	var floor := _quad(Vector2(3.0, 9.0), fine, 1.0, 12.0)
	floor.rotation.x = -PI / 2.0
	floor.position = Vector3(0.0, -0.1, -5.3)
	group.add_child(floor)
	case = case


func _group(named: String) -> Node3D:
	var group := Node3D.new()
	group.name = named
	add_child(group)
	return group


## Puts `shape`, whose size is in frame heights, at `at` (-1 to 1 across a 16:9 frame) and `distance` metres.
## `named` is for the things whose edges `aaa dof-edges` measures.
func _put(group: Node3D, shape: MeshInstance3D, at: Vector2, distance: float, named := "") -> void:
	if not named.is_empty():
		shape.name = named
	var height := view_height() * distance
	shape.scale = Vector3.ONE * height
	shape.position = Vector3(at.x * height * 8.0 / 9.0, at.y * height * 0.5, -distance)
	group.add_child(shape)


func _material(albedo: String) -> ShaderMaterial:
	var shader := Shader.new()
	shader.code = "shader_type spatial;\nrender_mode unshaded, cull_disabled;\nuniform sampler2D picture : source_color, repeat_enable, filter_linear_mipmap_anisotropic;\nuniform vec3 tint = vec3(1.0);\nuniform vec2 repeats = vec2(1.0);\nvoid fragment() { ALBEDO = %s; }\n" % albedo
	var material := ShaderMaterial.new()
	material.shader = shader
	return material


## `light` multiplies the picture (linear), so a wall can be brighter than white.
func _quad(size: Vector2, picture: Texture2D, light := 1.0, repeats := 1.0) -> MeshInstance3D:
	var material := _material("texture(picture, UV * repeats).rgb * tint")
	material.set_shader_parameter(&"picture", picture)
	material.set_shader_parameter(&"tint", Vector3.ONE * light)
	material.set_shader_parameter(&"repeats", Vector2(size.x / size.y, 1.0) * repeats if repeats != 1.0 else Vector2.ONE)
	var mesh := QuadMesh.new()
	mesh.size = size
	return _instance(mesh, material)


func _sphere(diameter: float, light: Color) -> MeshInstance3D:
	var material := _material("tint")
	material.set_shader_parameter(&"tint", Vector3(light.r, light.g, light.b))
	var mesh := SphereMesh.new()
	mesh.radius = diameter * 0.5
	mesh.height = diameter
	return _instance(mesh, material)


func _instance(mesh: Mesh, material: Material) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	return instance


func _flat(value: float) -> ImageTexture:
	var image := Image.create(4, 4, false, Image.FORMAT_RGB8)
	image.fill(Color(value, value, value))
	return ImageTexture.create_from_image(image)


## Seeded rectangles of many sizes and colours between two brightnesses (sRGB).
func _texture(seed_value: int, low: float, high: float, count: int, sides: Vector2i) -> ImageTexture:
	var random := RandomNumberGenerator.new()
	random.seed = seed_value
	var image := Image.create(512, 512, false, Image.FORMAT_RGB8)
	image.fill(Color(low, low, low))
	for i in count:
		var size := Vector2i(random.randi_range(sides.x, sides.y), random.randi_range(sides.x, sides.y))
		var at := Vector2i(random.randi_range(-50, 511), random.randi_range(-50, 511))
		image.fill_rect(Rect2i(at, size), Color(random.randf_range(low, high), random.randf_range(low, high),
				random.randf_range(low, high)))
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)
