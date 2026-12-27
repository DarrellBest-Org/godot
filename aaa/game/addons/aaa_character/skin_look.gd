class_name AaaSkinLook
extends Node
## Gives one character a skin of its own: a tone, and any other setting of the skin's material.
##
## Characters from one scene share its materials, so a change to one would show on all of them. This gives the character
## copies, which still share the shader and the textures. An AaaHead has materials of its own; those are changed as they are.

## Everything below it that has skin: body, head and what is worn.
@export var character: Node3D
## What is put on later gets the same skin, where it has any, and is given back without it.
@export var wardrobe: AaaWardrobe:
	set(value):
		if wardrobe != null:
			wardrobe.put_on.disconnect(_on_put_on)
			wardrobe.taken_off.disconnect(_on_taken_off)
		wardrobe = value
		if wardrobe != null:
			wardrobe.put_on.connect(_on_put_on)
			wardrobe.taken_off.connect(_on_taken_off)
## Names of the materials that are skin, as they are in the model. Those with the add-on's skin.gdshader always count.
@export var materials: PackedStringArray = []
## The tone that the skin's texture was painted in.
@export var painted := Color.WHITE:
	set(value):
		painted = value
		_changed()
## The tone it should have. Freckles, lips and blush change with it, each in proportion.
@export var tone := Color.WHITE:
	set(value):
		tone = value
		_changed()
## Other settings of the material by name, such as {"profile": 1, "oil": 0.4} for skin.gdshader or {"roughness": 0.6} for a
## StandardMaterial3D. Skins of another kind that lack a setting keep theirs.
@export var settings := {}:
	set(value):
		settings = value
		_changed()

var _seen := {}  # [mesh id, surface] -> {override: as it came, base: the material that showed, ours}
var _made := {}  # base -> {from: its values as they came, ours, written: names of settings changed}


func _ready() -> void:
	_changed()


func _changed() -> void:
	if is_node_ready() and character != null:
		apply()


## Shows the look. Call it after adding skin in another way than with the wardrobe, or after AaaHead.rebuild().
func apply() -> void:
	if character == null:
		push_error("AaaSkinLook: needs a character")
		return
	var seen := {}
	var made := {}
	for mesh: MeshInstance3D in AaaWardrobe.all_in(character, "MeshInstance3D"):
		for surface in mesh.get_surface_override_material_count():
			var key := [mesh.get_instance_id(), surface]
			var override := mesh.get_surface_override_material(surface)
			var entry: Dictionary = _seen.get(key, {})
			if entry.is_empty() or override != entry.ours:
				var base := override if override != null else mesh.mesh.surface_get_material(surface)
				if not _is_skin(base, mesh.mesh.surface_get_material(surface)):
					continue
				if not _made.has(base):
					var own := _in_head(mesh)
					_made[base] = {"from": base.duplicate() if own else base, "ours": base if own else base.duplicate(), "written": []}
				entry = {"override": override, "base": base, "ours": _made[base].ours}
				mesh.set_surface_override_material(surface, entry.ours)
			seen[key] = entry
			made[entry.base] = _made[entry.base]
	_seen = seen
	_made = made
	var unknown := settings.keys()
	for entry: Dictionary in _made.values():
		_write(entry, unknown)
	if not unknown.is_empty() and not _made.is_empty():
		push_error("AaaSkinLook: no skin of %s has the setting '%s'" % [character.name, "', '".join(unknown)])


func _is_skin(shown: Material, in_model: Material) -> bool:
	if shown is ShaderMaterial and shown.shader != null and shown.shader.resource_path.ends_with("aaa_character/shaders/skin.gdshader"):
		return true
	return shown != null and (materials.has(shown.resource_name) or in_model != null and materials.has(in_model.resource_name))


static func _in_head(node: Node) -> bool:
	while node != null and not node is AaaHead:
		node = node.get_parent()
	return node != null


func _write(entry: Dictionary, unknown: Array) -> void:
	_take_back(entry)
	var tint := &"albedo_tint" if entry.from is ShaderMaterial else &"albedo_color"
	var at := _property(entry.from, tint)
	if at == &"":
		push_error("AaaSkinLook: the skin material '%s' has no %s to give it a tone" % [entry.from.resource_name, tint])
	else:
		var was: Variant = entry.from.get(at)
		var linear := (was as Color if was != null else Color.WHITE).srgb_to_linear()
		var from := painted.srgb_to_linear()
		var to := tone.srgb_to_linear()
		for channel in 3:
			linear[channel] *= to[channel] / maxf(from[channel], 0.0001)
		entry.ours.set(at, linear.linear_to_srgb())
		entry.written.append(at)
	for setting: String in settings:
		at = _property(entry.from, setting)
		if at != &"":
			entry.ours.set(at, settings[setting])
			entry.written.append(at)
			unknown.erase(setting)


func _take_back(entry: Dictionary) -> void:
	for at: StringName in entry.written:
		entry.ours.set(at, entry.from.get(at))
	entry.written.clear()


## What a material calls a setting, or "" if it has none of that name.
static func _property(material: Material, setting: StringName) -> StringName:
	var at := StringName("shader_parameter/" + setting) if material is ShaderMaterial else setting
	for property in material.get_property_list():
		if property.name == at:
			return at
	return &""


func _on_put_on(_slot: StringName, _part: Node3D) -> void:
	_changed()


func _on_taken_off(_slot: StringName, part: Node3D) -> void:
	for mesh: MeshInstance3D in AaaWardrobe.all_in(part, "MeshInstance3D"):
		for surface in mesh.get_surface_override_material_count():
			var entry: Dictionary = _seen.get([mesh.get_instance_id(), surface], {})
			if entry.is_empty():
				continue
			if _in_head(mesh):
				_take_back(_made[entry.base])
			else:
				mesh.set_surface_override_material(surface, entry.override)
			_seen.erase([mesh.get_instance_id(), surface])
