@tool
class_name AaaTreeStand
extends Node3D
## A stand of trees or bushes: seeded picks from `models`, scattered over a rectangle on this node's XZ plane with a
## minimum spacing, outside the `keep_out` boxes. Every surface whose material name contains `leaf_material` gets the
## foliage add-on's leaf shader (alpha cut, light through the blade, wind) with the model's own textures. Instances are
## built at _ready and when a property changes, and are not saved with the scene. Models come from `aaa foliage-reduce`.

const LEAF_SHADER := preload("res://addons/aaa_foliage/shaders/leaf.gdshader")
const TRIES_PER_TREE := 40

@export var models: Array[PackedScene] = []:
	set(value):
		models = value
		_queue()
@export var stand_seed := 1:
	set(value):
		stand_seed = value
		_queue()
## Width (X) and depth (Z) of the area, centred on this node.
@export var region := Vector2(20.0, 10.0):
	set(value):
		region = value
		_queue()
## Trees wanted; fewer when the spacing leaves no room.
@export_range(0, 2000) var count := 10:
	set(value):
		count = value
		_queue()
## Least distance between two trunks, metres.
@export_range(0.0, 50.0, 0.1) var spacing := 3.0:
	set(value):
		spacing = value
		_queue()
@export var scale_range := Vector2(0.9, 1.2):
	set(value):
		scale_range = value
		_queue()
## Lean from upright, degrees, at most.
@export_range(0.0, 30.0, 0.5) var max_lean := 3.0:
	set(value):
		max_lean = value
		_queue()
## Local boxes no trunk may stand in (paths, buildings, sight lines). Only their X and Z count.
@export var keep_out: Array[AABB] = []:
	set(value):
		keep_out = value
		_queue()
@export var cast_shadows := true:
	set(value):
		cast_shadows = value
		_queue()
@export_group("Leaves")
@export var leaf_material := "leaves"
## One tint per tree is picked between these two, so a stand is not one green. A few steps (TINT_STEPS), to share materials.
@export var tint_a := Color(1.0, 1.0, 1.0):
	set(value):
		tint_a = value
		_queue()
@export var tint_b := Color(1.0, 0.92, 0.7):
	set(value):
		tint_b = value
		_queue()
@export_range(0.0, 4.0, 0.05) var transmission := 1.4:
	set(value):
		transmission = value
		_queue()
@export_range(0.0, 0.2, 0.001) var wind_amplitude := 0.012:
	set(value):
		wind_amplitude = value
		_queue()

const TINT_STEPS := 4

var _trees: Array[Node3D] = []
var _materials: Dictionary[String, ShaderMaterial] = {}
var _queued := false


func _ready() -> void:
	_build()


## Local transform and model index of every tree: [[Transform3D, int, tint step], ...]. Same settings, same list.
func placements() -> Array[Array]:
	var rng := RandomNumberGenerator.new()
	rng.seed = stand_seed
	var placed: Array[Array] = []
	if models.is_empty():
		return placed
	var tries := count * TRIES_PER_TREE
	while placed.size() < count and tries > 0:
		tries -= 1
		var at := Vector3((rng.randf() - 0.5) * region.x, 0.0, (rng.randf() - 0.5) * region.y)
		# Everything random is drawn before the tests, so a rejected spot never shifts the trees after it by chance.
		var yaw := rng.randf() * TAU
		var lean_way := rng.randf() * TAU
		var lean := deg_to_rad(rng.randf() * max_lean)
		var size := rng.randf_range(scale_range.x, scale_range.y)
		var model := rng.randi() % models.size()
		var tint := rng.randi() % TINT_STEPS
		if _blocked(at) or placed.any(func(other: Array) -> bool:
				return (other[0] as Transform3D).origin.distance_to(at) < spacing):
			continue
		var turn := Basis(Vector3(cos(lean_way), 0.0, sin(lean_way)), lean) * Basis(Vector3.UP, yaw)
		placed.append([Transform3D(turn.scaled(Vector3.ONE * size), at), model, tint])
	return placed


func _blocked(at: Vector3) -> bool:
	for box in keep_out:
		if at.x > box.position.x and at.x < box.end.x and at.z > box.position.z and at.z < box.end.z:
			return true
	return false


func _queue() -> void:
	if _queued or not is_node_ready():
		return
	_queued = true
	_rebuild_later.call_deferred()


func _rebuild_later() -> void:
	_queued = false
	_build()


func _build() -> void:
	for tree in _trees:
		tree.queue_free()
	_trees.clear()
	_materials.clear()
	for entry in placements():
		var tree := models[entry[1]].instantiate() as Node3D
		add_child(tree, false, Node.INTERNAL_MODE_FRONT)
		tree.transform = entry[0]
		_trees.append(tree)
		var parts: Array[Node] = tree.find_children("*", "MeshInstance3D", true, false)
		if tree is MeshInstance3D:
			parts.append(tree)
		for part: MeshInstance3D in parts:
			part.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
			part.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast_shadows
				else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
			for surface in part.mesh.get_surface_count():
				var material := part.mesh.surface_get_material(surface)
				if material is BaseMaterial3D and leaf_material in material.resource_name:
					part.set_surface_override_material(surface, _leaves(material, entry[2]))


func _leaves(source: BaseMaterial3D, step: int) -> ShaderMaterial:
	var key := "%d_%d" % [source.get_instance_id(), step]
	if not _materials.has(key):
		var material := ShaderMaterial.new()
		material.shader = LEAF_SHADER
		material.set_shader_parameter(&"instanced", false)
		material.set_shader_parameter(&"albedo_texture", source.albedo_texture)
		material.set_shader_parameter(&"normal_texture", source.normal_texture)
		material.set_shader_parameter(&"tint", tint_a.lerp(tint_b, float(step) / float(TINT_STEPS - 1)))
		material.set_shader_parameter(&"transmission", transmission)
		material.set_shader_parameter(&"wind_amplitude", wind_amplitude)
		_materials[key] = material
	return _materials[key]
