@tool
class_name GroveGrass
extends Node3D
## Dry grass round the grove's trees: tufts of a scanned grass, scattered by seed into square patches, so the ones out
## of sight are culled.

const GRASS := preload("res://assets/polyhaven/grass_bermuda_01/grass_bermuda_01_1k.gltf")
const ALPHA := preload("res://assets/polyhaven/grass_bermuda_01/grass_bermuda_01_alpha_1k.jpg")
const STRAW := preload("res://slices/grove/dry_grass.gdshader")
const PATCH := 8.0

## Tufts per square metre in the thick of it; bare spots come from the noise.
@export var density := 75.0
@export var region := Rect2(-64.0, -20.0, 128.0, 44.0)
## The tufts' size over the scan's (the scan is lawn, 10 cm tall).
@export var tuft_size := Vector2(2.2, 4.6)
@export var grass_seed := 4


func _ready() -> void:
	for child in get_children(true):
		child.free()
	var meshes: Array[Mesh] = []
	var source := GRASS.instantiate()
	for part: MeshInstance3D in source.find_children("*medium*", "MeshInstance3D"):
		meshes.append(part.mesh)
	source.free()
	var material := ShaderMaterial.new()
	material.shader = STRAW
	material.set_shader_parameter(&"alpha_texture", ALPHA)
	var rng := RandomNumberGenerator.new()
	rng.seed = grass_seed
	var cover := FastNoiseLite.new()
	cover.seed = grass_seed
	cover.frequency = 0.22
	var across := Vector2i((region.size / PATCH).ceil())
	for patch in across.x * across.y:
		var corner := region.position + Vector2(patch % across.x, patch / across.x) * PATCH
		for mesh in meshes:
			_patch(corner, mesh, material, rng, cover, int(density * PATCH * PATCH / meshes.size()))


func _patch(corner: Vector2, mesh: Mesh, material: Material, rng: RandomNumberGenerator, cover: Noise,
		tries: int) -> void:
	var places: Array[Transform3D] = []
	var colours: Array[Color] = []
	for _try in tries:
		var at := corner + Vector2(rng.randf(), rng.randf()) * PATCH
		var thick := clampf(cover.get_noise_2dv(at) * 1.5 + 0.8, 0.0, 1.0)
		var turn := Basis.from_euler(Vector3(rng.randfn(0.0, 0.14), rng.randf() * TAU, rng.randfn(0.0, 0.14)))
		var size := lerpf(tuft_size.x, tuft_size.y, rng.randf() * thick)
		if rng.randf() < thick:
			places.append(Transform3D(turn.scaled(Vector3.ONE * size), Vector3(at.x, -0.01, at.y)))
			colours.append(Color(1.0, 0.97, 0.9).lerp(Color(0.72, 0.7, 0.58), rng.randf()))
	if places.is_empty():
		return
	var tufts := MultiMesh.new()
	tufts.transform_format = MultiMesh.TRANSFORM_3D
	tufts.use_colors = true
	tufts.mesh = mesh
	tufts.instance_count = places.size()
	for i in places.size():
		tufts.set_instance_transform(i, places[i])
		tufts.set_instance_color(i, colours[i])
	var drawn := MultiMeshInstance3D.new()
	drawn.multimesh = tufts
	drawn.material_override = material
	drawn.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(drawn, false, Node.INTERNAL_MODE_BACK)
