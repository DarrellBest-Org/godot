@tool
class_name AaaHead
extends Node3D
## A person's head and shoulders from a folder that aaa/blender/character/build_head.py wrote: its mesh, skin maps,
## grooms and eye measures, put together with this add-on's skin, eye, cloth and hair shaders.
##
## The camera or world needs a Compositor with an AaaSkinScatter effect: without it Godot's own, much wider scattering blurs
## the skin. Exported games must include *.hair and *.json files (export preset, "Filters to export non-resource files").

const SHADERS := "res://addons/aaa_character/shaders/%s.gdshader"
## Root thickness of each groom's strands, in metres.
const WIDTHS := {"scalp": 0.00007, "beard": 0.00009, "brows": 0.00007, "fuzz": 0.00002, "lashes": 0.00008}

## The folder with head.glb and head.json.
@export_dir var folder := "":
	set(value):
		folder = value
		if is_inside_tree():
			rebuild()
@export var iris_tint := Color(0.50, 0.53, 0.48)
@export var cloth_tint := Color(0.17, 0.175, 0.19)
## Which AaaSkinScatter profile the skin uses.
@export_range(0, 3) var skin_profile := 0
## Share of the strands to build, for heads that are never seen up close.
@export_range(0.0, 1.0, 0.01) var hair_density := 1.0


func _ready() -> void:
	rebuild()


## Builds the head again, after a change to any property but `folder` (which does it itself). True if it worked.
func rebuild() -> bool:
	for child in get_children(true):
		if child.owner == null and child.has_meta(&"aaa_head"):
			remove_child(child)
			child.queue_free()
	if folder == "":
		return false
	var measures: Variant = JSON.parse_string(FileAccess.get_file_as_string(folder.path_join("head.json")))
	var packed := load(folder.path_join("head.glb")) as PackedScene
	if measures is not Dictionary or packed == null:
		push_error("AaaHead: %s has no head.glb and head.json" % folder)
		return false
	var model := packed.instantiate() as Node3D
	model.set_meta(&"aaa_head", true)
	add_child(model, false, Node.INTERNAL_MODE_FRONT)
	for mesh: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
		for surface in mesh.mesh.get_surface_count():
			var slot := mesh.mesh.surface_get_material(surface).resource_name
			mesh.set_surface_override_material(surface, _material(slot, str(mesh.name), measures))
	for groom: String in WIDTHS:
		var path := folder.path_join(groom + ".hair")
		if hair_density <= 0.0 or not FileAccess.file_exists(path):
			continue
		var hair := AaaHair.new()
		hair.name = groom.capitalize()
		hair.density = hair_density
		hair.groom = path
		hair.material_override = _shader("hair", {
			"width": WIDTHS[groom],
			"hide_below": 0.12 if groom == "fuzz" else 0.0,
		})
		if groom == "fuzz":
			hair.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		model.add_child(hair)
	return true


func _material(slot: String, mesh_name: String, measures: Dictionary) -> Material:
	if slot.begins_with("skin_"):
		var part := folder.path_join(slot.trim_prefix("skin_"))
		return _shader("skin", {
			"albedo_texture": load(part + "_albedo.jpg"),
			"normal_texture": load(part + "_normal.png"),
			"surface_texture": load(part + "_surface.jpg"),
			"use_surface_texture": true,
			"profile": skin_profile,
			# The neck ends under the collar: its open rim looks as thin as an ear to a lamp behind it.
			"transmission": 4.0 if slot == "skin_face" else 0.0,
		})
	match slot:
		"eye":
			var eye: Dictionary = measures["eyes"][0 if mesh_name.begins_with("EyeL") else 1]
			return _shader("eye", {
				"tip": eye["tip"],
				"iris_radius": eye["iris"],
				"lid_shade": Vector3(0.75, eye["lids"][0], eye["lids"][1]),
				"iris_tint": iris_tint,
				"iris_texture": load("res://addons/aaa_character/textures/iris.png"),
				"sclera_texture": load("res://addons/aaa_character/textures/sclera.jpg"),
			})
		"tears":
			return _shader("tears", {})
		"cloth":
			return _shader("cloth", {
				"albedo_tint": cloth_tint,
				"weave_normal": load("res://addons/aaa_character/textures/knit_normal.png"),
				"weave_height": load("res://addons/aaa_character/textures/knit_height.png"),
			})
	var inside := StandardMaterial3D.new()  # teeth and gums
	inside.albedo_color = Color(0.8, 0.75, 0.65) if slot == "teeth" else Color(0.35, 0.1, 0.08)
	inside.roughness = 0.3
	return inside


func _shader(shader: String, parameters: Dictionary) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = load(SHADERS % shader)
	for key: String in parameters:
		material.set_shader_parameter(key, parameters[key])
	return material
