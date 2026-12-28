class_name AaaBodySliders
extends Node
## Changes the shape of a body, of everything worn on it and of its bones together, with sliders from -1 to 1.
##
## The body and the parts made for it have blend shapes with the same names. A longer thigh also needs its knee farther
## down, so each shape says how far it moves the bones. A part without a slider's shapes keeps its form, and goes with the
## bones.

## After the shape of the body has changed.
signal changed

## Whose bones move, and whose meshes change: all those below it.
@export var skeleton: Skeleton3D
## What is put on later gets the same shape, and is given back without it.
@export var wardrobe: AaaWardrobe:
	set(value):
		if wardrobe != null:
			wardrobe.put_on.disconnect(_on_put_on)
			wardrobe.taken_off.disconnect(_on_taken_off)
		wardrobe = value
		if wardrobe != null:
			wardrobe.put_on.connect(_on_put_on)
			wardrobe.taken_off.connect(_on_taken_off)
## For each slider the blend shapes that -1 and 1 show, "" for none: {"height": ["height_down", "height_up"]}.
@export var sliders := {}
## For each blend shape how far it moves the bones, in metres and the skeleton's space: {"height_up": {"Hips": Vector3(0,
## 0.07, 0)}}. Arrays of three numbers will do. A bone that is not named moves with the one above it.
## See [method measure_moves] if a body came without them.
@export var bone_moves := {}

const RESTS := &"_aaa_built_rests"

var _values := {}
var _seen := {}  # mesh id -> {mesh, skin: as it came, ours: Skin, before: {shape: value}}


func set_slider(slider: String, value: float) -> void:
	set_sliders({slider: value})


func get_slider(slider: String) -> float:
	return _values.get(slider, 0.0)


## Sets several at once, which costs as much as setting one. Others keep their values.
func set_sliders(values: Dictionary) -> void:
	for slider: String in values:
		if not sliders.has(slider):
			push_error("AaaBodySliders: no slider %s" % slider)
			continue
		_values[slider] = clampf(values[slider], -1.0, 1.0)
	apply()


## Shows the sliders' values. Call it after adding a mesh to the skeleton in another way than with the wardrobe.
func apply() -> void:
	if skeleton == null:
		push_error("AaaBodySliders: needs a skeleton")
		return
	var shown := strengths()
	var active := shown.keys().filter(func(shape: String) -> bool: return shown[shape] > 0.0)
	var built := _built(skeleton)
	var now := _moved(built, active, shown)
	for bone in skeleton.get_bone_count():
		var parent := skeleton.get_bone_parent(bone)
		var rest := now[bone] if parent < 0 else now[parent].affine_inverse() * now[bone]
		var by := rest.origin - skeleton.get_bone_rest(bone).origin
		if not by.is_zero_approx():  # What an animation or a ragdoll did to the pose stays.
			skeleton.set_bone_pose_position(bone, skeleton.get_bone_pose_position(bone) + by)
			skeleton.set_bone_rest(bone, rest)
	var skins := {}
	for mesh: MeshInstance3D in skeleton.find_children("*", "MeshInstance3D", true, false):
		_shape(mesh, shown, active, built, skins)
	for id: int in _seen.keys():
		if not is_instance_id_valid(id):
			_seen.erase(id)
	changed.emit()


## How much of each blend shape the sliders show, from 0 to 1.
func strengths() -> Dictionary:
	var out := {}
	for slider: String in sliders:
		var value := get_slider(slider)
		for side in 2:
			var shape := str(sliders[slider][side]) if sliders[slider][side] != null else ""
			if shape != "":
				out[shape] = maxf(out.get(shape, 0.0), maxf(value if side == 1 else -value, 0.0))
	return out


## The place of each bone at rest as the body was built, whatever the sliders show.
static func built_rest(of: Skeleton3D, bone: int) -> Transform3D:
	return _built(of)[bone]


static func _built(of: Skeleton3D) -> Array[Transform3D]:
	var own: Array[Transform3D] = []
	own.assign(of.get_meta(RESTS, []))
	for bone in range(own.size(), of.get_bone_count()):  # All at first, later those that a part brought.
		own.append(of.get_bone_rest(bone))
	of.set_meta(RESTS, own)
	var out: Array[Transform3D] = []
	out.resize(own.size())
	for bone in _parents_first(of):
		var parent := of.get_bone_parent(bone)
		out[bone] = own[bone] if parent < 0 else out[parent] * own[bone]
	return out


static func _parents_first(of: Skeleton3D) -> PackedInt32Array:
	var order := of.get_parentless_bones()
	var at := 0
	while at < order.size():
		order.append_array(of.get_bone_children(order[at]))
		at += 1
	return order


## The bones at rest with only some of the shapes shown.
func _moved(built: Array[Transform3D], shapes: Array, strengths: Dictionary) -> Array[Transform3D]:
	var out := built.duplicate()
	var order := _parents_first(skeleton)
	for shape: String in shapes:
		var moves: Dictionary = bone_moves.get(shape, {})
		var by := {-1: Vector3.ZERO}
		for bone in order:
			var move: Variant = moves.get(skeleton.get_bone_name(bone))
			by[bone] = by[skeleton.get_bone_parent(bone)] if move == null else Vector3(move[0], move[1], move[2])
			out[bone].origin += by[bone] * strengths[shape]
	return out


func _shape(mesh: MeshInstance3D, strengths: Dictionary, active: Array, built: Array[Transform3D], skins: Dictionary) -> void:
	var id := mesh.get_instance_id()
	if not _seen.has(id):
		_seen[id] = {"skin": mesh.skin, "ours": null, "before": {}}
	var seen: Dictionary = _seen[id]
	if mesh.skin != seen.ours:
		seen.skin = mesh.skin
	var has := []
	for shape: String in strengths:
		var at := mesh.find_blend_shape_by_name(shape)
		if at < 0:
			continue
		if not seen.before.has(shape):
			seen.before[shape] = mesh.get_blend_shape_value(at)
		mesh.set_blend_shape_value(at, strengths[shape])
		if active.has(shape):
			has.append(shape)
	if mesh.skeleton.is_empty() or mesh.get_node_or_null(mesh.skeleton) != skeleton:
		return  # Fixed to a bone, like a tear line to the head.
	# The shapes have moved the vertices already. Bound to the bones where these shapes put them, they are not moved twice.
	var key := [seen.skin, has]
	if not skins.has(key):
		skins[key] = seen.skin if has.is_empty() and seen.skin != null else _bound(seen.skin, built, _moved(built, has, strengths))
	seen.ours = skins[key]
	mesh.skin = seen.ours


func _bound(skin: Skin, built: Array[Transform3D], now: Array[Transform3D]) -> Skin:
	var out := Skin.new()
	if skin == null:  # Then the engine binds a mesh to the bones where they are at rest, which must not follow them.
		for bone in built.size():
			out.add_named_bind(skeleton.get_bone_name(bone), now[bone].affine_inverse())
		return out
	out = skin.duplicate()
	for bind in skin.get_bind_count():
		var name := skin.get_bind_name(bind)
		var bone := skin.get_bind_bone(bind) if name == &"" else skeleton.find_bone(name)
		if bone >= 0:
			out.set_bind_pose(bind, now[bone].affine_inverse() * built[bone] * skin.get_bind_pose(bind))
	return out


func _on_put_on(_slot: StringName, _part: Node3D) -> void:
	apply()


func _on_taken_off(_slot: StringName, part: Node3D) -> void:
	for mesh: MeshInstance3D in AaaWardrobe.all_in(part, "MeshInstance3D"):
		var seen: Dictionary = _seen.get(mesh.get_instance_id(), {})
		# Wardrobe may already have restored an explicit binding. Undo only our own remaining override.
		if seen.get("ours") != null and mesh.skin == seen.ours:
			mesh.skin = seen.skin
		for shape: String in seen.get("before", {}):
			mesh.set_blend_shape_value(mesh.find_blend_shape_by_name(shape), seen.before[shape])
		_seen.erase(mesh.get_instance_id())


## Works out [member bone_moves] for blend shapes of a body: each bone goes with the skin that it holds. Some joints
## end about 2 cm off, so use the numbers of whoever made the shapes if there are any. Takes a while: do it
## once, and store the result.
static func measure_moves(body: MeshInstance3D, of: Skeleton3D, shapes: Array) -> Dictionary:
	var skin := body.skin if body.skin != null else of.create_skin_from_rest_transforms()
	var bones := PackedInt32Array()
	for bind in skin.get_bind_count():
		bones.append(skin.get_bind_bone(bind) if skin.get_bind_name(bind) == &"" else of.find_bone(skin.get_bind_name(bind)))
	var sums := {}
	var held := {}
	# TrimmedMesh forwards its source's shape arrays without changing their interpretation.
	var source := body.mesh
	while source != null and source.is_class("TrimmedMesh"):
		source = source.get(&"source") as Mesh
	var relative: bool = source is ArrayMesh and source.blend_shape_mode == Mesh.BLEND_SHAPE_MODE_RELATIVE
	for shape: String in shapes:
		sums[shape] = {}
	for surface in body.mesh.get_surface_count():
		var arrays := body.mesh.surface_get_arrays(surface)
		var shaped := body.mesh.surface_get_blend_shape_arrays(surface)
		var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		if arrays[Mesh.ARRAY_BONES] == null:
			continue
		var binds: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
		var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
		var each := binds.size() / points.size()
		for i in weights.size():
			if weights[i] > 0.0:
				held[bones[binds[i]]] = held.get(bones[binds[i]], 0.0) + weights[i]
		for shape: String in shapes:
			var at := body.find_blend_shape_by_name(shape)
			if at < 0:
				continue
			var to: PackedVector3Array = shaped[at][Mesh.ARRAY_VERTEX]
			for i in weights.size():
				if weights[i] > 0.0:
					var point := i / each
					var by := to[point] if relative else to[point] - points[point]
					sums[shape][bones[binds[i]]] = sums[shape].get(bones[binds[i]], Vector3.ZERO) + by * weights[i]
	var out := {}
	for shape: String in shapes:
		out[shape] = {}
		for bone: int in sums[shape]:
			if held[bone] > 0.5:
				out[shape][of.get_bone_name(bone)] = sums[shape][bone] / held[bone]
	return out


func _get_property_list() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for slider: String in sliders:
		out.append({"name": "slider/" + slider, "type": TYPE_FLOAT, "usage": PROPERTY_USAGE_DEFAULT, "hint": PROPERTY_HINT_RANGE, "hint_string": "-1,1,0.01"})
	return out


func _get(property: StringName) -> Variant:
	var slider := property.trim_prefix("slider/")
	return get_slider(slider) if slider != property and sliders.has(slider) else null


func _set(property: StringName, value: Variant) -> bool:
	var slider := property.trim_prefix("slider/")
	if slider == property:
		return false
	if skeleton != null and sliders.has(slider):
		set_slider(slider, value)
	else:
		_values[slider] = clampf(value, -1.0, 1.0)  # Read from a scene ahead of the rest.
	return true


func _ready() -> void:
	if skeleton != null and not _values.is_empty():
		apply()
