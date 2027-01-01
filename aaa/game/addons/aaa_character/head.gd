@tool
class_name AaaHead
extends Node3D
## A person's head and shoulders from a folder that aaa/blender/character/build_head.py wrote: its mesh, skin maps,
## grooms, eye measures and face rig, put together with this add-on's skin, eye, cloth and hair shaders.
##
## The face moves by expressions, 55 with ARKit's names ("jawOpen", "mouthSmile_L", ...; `expressions()` lists them): call
## `set_expression`, or animate the properties expression/<name>. `gaze` or `look_at_point` turns the eyes, and the lids go
## with them. `alive` adds blinks and the small movements of a face at rest.
##
## A head built to sit on another body's neck (build_head.py --neck) hangs from that body's head bone by `mount`, and
## `neck_movement` lets the end of its neck go with the body.
##
## The camera or world needs a Compositor with an AaaSkinScatter effect: without it Godot's own, much wider scattering blurs
## the skin. Exported games must include *.hair, *.rig and *.json files (export preset, "Filters to export non-resource files").

const SHADERS := "res://addons/aaa_character/shaders/%s.gdshader"
## Root thickness of each groom's strands, in metres; head.json's "widths" goes before it.
const WIDTHS := {"scalp": 0.00007, "beard": 0.00009, "brows": 0.00007, "fuzz": 0.00002, "lashes": 0.00008}
const WHOLE: Array[String] = ["brows", "lashes"]  # so few hairs that each counts
## Share of the light that strands pass on to each other: all of it in a thick head of hair, little in thin growth, where
## it is lost to the skin. head.json's "scatter" goes before it.
const LID_SHADE := 0.88
const SCATTER := {"lashes": 0.3}
## Degrees of gaze at which the lids' look expressions are at full strength, and the farthest an eye turns.
const LOOK := 35.0

## The folder with head.glb and head.json.
@export_dir var folder := "":
	set(value):
		folder = value
		if is_inside_tree():
			rebuild()
## Over the eye colour the head came with.
@export var iris_tint := Color.WHITE
@export var cloth_tint := Color(0.17, 0.175, 0.19)
## Which AaaSkinScatter profile the skin uses; -1 is the one the head came with.
@export_range(-1, 3) var skin_profile := -1
## Share of the strands to build (see AaaHair.density): 1 is all of them, for close-ups, and takes much memory and time.
## 0 is no hair. Brows and lashes are few and always whole.
@export_range(0.0, 1.0, 0.01) var hair_density := AaaHair.USUAL:
	set(value):
		var some := value > 0.0 and hair_density > 0.0
		if value == hair_density:
			return
		hair_density = value
		if not is_inside_tree():
			return
		if not some:
			rebuild()
			return
		for hair: AaaHair in find_children("*", "AaaHair", true, false):
			if hair.name.to_lower() not in WHOLE:
				hair.density = value
## Where the eyes look, in degrees to the wearer's left and up from straight ahead.
@export var gaze := Vector2.ZERO:
	set(value):
		gaze = value
		_stale = true
## How much the face lives by itself: 0 is a mask, 1 a person at rest.
@export_range(0.0, 1.0, 0.01) var alive := 0.0
## Two heads with the same number blink together.
@export var alive_seed := 1

## How far the body's neck has moved against the head since the rest pose, in this node's space (`follow_neck` works it
## out from two bones). Only heads built for a body's neck follow it.
var neck_movement := Transform3D.IDENTITY:
	set(value):
		if value == neck_movement:
			return
		neck_movement = value
		if _rig != null:
			_rig.bend_neck(value)
## Where this head goes on the body it was built for, in the space its neck was measured in; the identity for others.
var mount := Transform3D.IDENTITY

var _rig: AaaFaceRig
var _built_as := []  # what all that was set to when it was built last
var _names: PackedStringArray = []
var _name_index := {}
var _strengths := {}
var _ordered := PackedFloat32Array()
var _speech := PackedFloat32Array()
var _speech_active := false
var _idx_jaw_open := -1
var _idx_mouth_close := -1
var _eye_idx := PackedInt32Array()  # per side (L, R): blink, squint, lookUp, lookDown, lookOut, lookIn, wide
var _idle: AaaFaceIdle
var _eyes: Array[MeshInstance3D] = []
var _eye_measures: Array = []
var _stale := false


func _ready() -> void:
	if _built_as != _wanted():  # it may have been built before it came here
		rebuild()


func _wanted() -> Array:
	return [folder, iris_tint, cloth_tint, skin_profile, hair_density]


## What a head needs that takes long to read, got ready on other threads while the game goes on: hold on to it, and as soon as it
## is `done`, a head from that folder is there within a frame, with its hair. `AaaBody.bring_head` does all that.
class Kit:
	signal ended
	var done := false
	var _left := 1
	var _hairs: Array[AaaHair.Build] = []
	var _held := []

	func _one_less() -> void:
		_left -= 1
		if _left == 0:
			done = true
			ended.emit()

	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE:
			for hair in _hairs:
				AaaHair.give_up(hair)


static var _keeps := {}  # what all heads share, for good: a shader that nobody holds is made anew for the next head


static func kept(path: String) -> Resource:
	if not _keeps.has(path):
		_keeps[path] = load(path)
	return _keeps[path]


static func prepare(from: String, density := AaaHair.USUAL) -> Kit:
	var kit := Kit.new()
	for groom: String in WIDTHS:
		var path := from.path_join(groom + ".hair")
		if density <= 0.0 or not FileAccess.file_exists(path):
			continue
		var hair := AaaHair.want(path, 1.0 if groom in WHOLE else density)
		kit._hairs.append(hair)
		if not hair.done:
			kit._left += 1
			hair.ended.connect(kit._one_less, CONNECT_ONE_SHOT)
	var found := []
	var aside := AaaAside.begin(func(_aside: AaaAside) -> void:
		found.append(AaaFaceRig.read(from.path_join("head.rig")))
		for file in ResourceLoader.list_directory(from):
			if file.get_extension() in ["glb", "jpg", "png"]:
				found.append(load(from.path_join(file)))
		for shader: String in ["skin", "eye", "tears", "cloth", "mouth", "hair"]:
			found.append(load(SHADERS % shader))
		for texture: String in ["iris.png", "sclera.jpg", "knit_normal.png", "knit_height.png"]:
			found.append(load("res://addons/aaa_character/textures/" + texture)))
	var weak: WeakRef = weakref(kit)  # who gives it up has no more to do with it
	aside.ended.connect(func() -> void:
		var it: Kit = weak.get_ref()
		if it == null:
			return
		if not found.is_empty() and found[0] != null:
			AaaFaceRig.keep(from.path_join("head.rig"), found[0])
		it._held = found
		it._one_less(), CONNECT_ONE_SHOT)
	return kit


func _process(delta: float) -> void:
	if alive > 0.0 and not Engine.is_editor_hint():
		if _idle == null:
			_idle = AaaFaceIdle.new(alive_seed)
		_idle.advance(delta)
		_stale = true
	elif _idle != null:
		_idle = null
		_stale = true
	if _stale:
		_show()


## The names of this head's expressions.
func expressions() -> PackedStringArray:
	return _names


## Sets an expression's strength: 0 none, 1 full. False (with an error) if the head has no such expression.
func set_expression(expression: StringName, strength: float) -> bool:
	if not _names.is_empty() and not _names.has(expression):
		push_error("AaaHead: no expression %s" % expression)
		return false
	_strengths[str(expression)] = strength
	_stale = true
	return true


func get_expression(expression: StringName) -> float:
	return _strengths.get(str(expression), 0.0)


## Applies a speech weight layer (aligned to `expressions()`) that blends over user expressions without overwriting
## them. Copies in place when sized to match (zero per-frame heap allocation).
func apply_speech(weights: PackedFloat32Array) -> void:
	if _names.is_empty() or weights.size() != _names.size():
		return
	if _speech.size() != _names.size():
		_speech.resize(_names.size())
	for i in _names.size():
		_speech[i] = weights[i]
	_speech_active = true
	_stale = true


## Removes the speech weight layer, returning the head cleanly to its user expressions.
func clear_speech() -> void:
	if not _speech_active:
		return
	_speech_active = false
	_stale = true


## True while an external lip-sync driver has an active speech layer on this head.
func has_speech() -> bool:
	return _speech_active


## Turns the eyes to a point in the world, as far as eyes go.
func look_at_point(point: Vector3) -> void:
	if _eye_measures.is_empty():
		return
	var between := (_centre(0) + _centre(1)) * 0.5
	gaze = _angles(to_local(point) - between)


## Bends the neck with a body: the poses of its neck and head bones now and at rest, all in the skeleton's space.
## `mount` must be in the head bone's space.
func follow_neck(neck: Transform3D, head: Transform3D, neck_rest: Transform3D, head_rest: Transform3D) -> void:
	var here := head * mount
	var at_rest := head_rest * mount
	neck_movement = here.affine_inverse() * neck * neck_rest.affine_inverse() * at_rest


## Whether it was built for a body's neck, and bends with it.
func has_neck() -> bool:
	return _rig != null and mount != Transform3D.IDENTITY


## Whether one of its meshes is skin, and not eyes, mouth or hair.
func is_skin(mesh: MeshInstance3D) -> bool:
	var material := mesh.get_surface_override_material(0) as ShaderMaterial if mesh.get_surface_override_material_count() > 0 else null
	return material != null and material.shader.resource_path == SHADERS % "skin"


## How much a vertex of one of its meshes, given the arrays of that mesh, goes with `neck_movement`.
func neck_share(arrays: Array, vertex: int) -> float:
	return share_of_neck(_rig, arrays, vertex)


## The same without the head, for another thread, with what `neck_rig` gives.
static func share_of_neck(rig: AaaFaceRig, arrays: Array, vertex: int) -> float:
	var rides: Variant = arrays[Mesh.ARRAY_TEX_UV2]
	return rig.neck_share(roundi(rides[vertex].x)) if rides != null else 0.0


func neck_rig() -> AaaFaceRig:
	_rig.neck_share(0)  # it reads its table the first time
	return _rig


func _get_property_list() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for expression in _names:
		out.append({
			"name": "expression/" + expression, "type": TYPE_FLOAT, "hint": PROPERTY_HINT_RANGE, "hint_string": "0,1,0.01",
			"usage": PROPERTY_USAGE_DEFAULT if get_expression(expression) != 0.0 else PROPERTY_USAGE_EDITOR,
		})
	return out


func _get(property: StringName) -> Variant:
	return get_expression(property.trim_prefix("expression/")) if property.begins_with("expression/") else null


func _set(property: StringName, value: Variant) -> bool:
	return property.begins_with("expression/") and set_expression(property.trim_prefix("expression/"), value)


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
	_rig = AaaFaceRig.load_file(folder.path_join("head.rig"))
	if _rig == null:
		return false
	_names = PackedStringArray(measures["expressions"])
	_cache_indices()
	_eye_measures = measures["eyes"]
	_eyes.clear()
	mount = Transform3D.IDENTITY
	if measures.has("mount"):
		var axes: Array = measures["mount"]
		mount = Transform3D(_vector(axes[0]), _vector(axes[1]), _vector(axes[2]), _vector(axes[3]))
	notify_property_list_changed()
	var model := packed.instantiate() as Node3D
	model.set_meta(&"aaa_head", true)
	add_child(model, false, Node.INTERNAL_MODE_FRONT)
	for mesh: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
		for surface in mesh.mesh.get_surface_count():
			var slot := mesh.mesh.surface_get_material(surface).resource_name
			var material := _material(slot, mesh, measures)
			mesh.set_surface_override_material(surface, material)
			if slot != "cloth" and slot != "eye":
				_rig.drive(material)
	for eye in ["EyeL", "EyeR"]:
		_eyes.append(model.find_child(eye, true, false) as MeshInstance3D)
	var widths: Dictionary = WIDTHS.merged(measures.get("widths", {}), true)
	var scatter: Dictionary = SCATTER.merged(measures.get("scatter", {}), true)
	for groom: String in WIDTHS:
		var path := folder.path_join(groom + ".hair")
		if hair_density <= 0.0 or not FileAccess.file_exists(path):
			continue
		var passed: float = scatter.get(groom, 1.0)
		var hair := AaaHair.new()
		hair.name = groom.capitalize()
		hair.density = 1.0 if groom in WHOLE else hair_density
		hair.groom = path
		hair.material_override = _shader("hair", {
			"width": widths[groom],
			"taper": measures.get("taper", 0.35) if groom == "scalp" else 0.35,
			"roughness": measures.get("roughness", 0.32) if groom == "scalp" else 0.32,
			"root_pigment": measures.get("root_pigment", 0.0) if groom == "scalp" else 0.0,
			"hide_below": 0.12 if groom == "fuzz" else 0.0,
			"scatter": passed,
			"sky_scatter": 0.9 * minf(passed, 1.0),
			"forward": measures.get("forward", 0.0) if groom == "scalp" else 0.0,
			# Short hairs lie bent every way, so they never line up into one bright streak.
			"specular": 1.0 if groom == "scalp" else 0.45,
		})
		if groom == "fuzz":
			hair.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		model.add_child(hair)
		_rig.drive(hair.material_override)
	_rig.bend_neck(neck_movement)
	_show()
	_built_as = _wanted()
	return true


## Puts the current expressions, speech layer, gaze and idle life on the face (zero heap allocations per frame).
func _show() -> void:
	_stale = false
	if _rig == null:
		return
	var n := _ordered.size()
	_ordered.fill(0.0)
	for expression: String in _strengths:
		var idx: int = _name_index.get(expression, -1)
		if idx >= 0:
			_ordered[idx] = _strengths[expression]
	if _speech_active and _speech.size() == n:
		# On this rig mouthClose is a corrective for jawOpen, not a standalone lip pose.
		# A full unpaired corrective can carry the lower lip through the upper lip and nose.
		# The speech value is closure intent: suppress a user-open jaw, blend the speech
		# jaw as authored, then limit the corrective to the remaining actual jaw travel.
		var close := clampf(_speech[_idx_mouth_close], 0.0, 1.0) if _idx_mouth_close >= 0 else 0.0
		if _idx_jaw_open >= 0 and close > 0.0:
			_ordered[_idx_jaw_open] *= 1.0 - close
		for i in n:
			if i == _idx_mouth_close and _idx_jaw_open >= 0:
				continue
			var s := _speech[i]
			if s > 0.0:
				_ordered[i] = clampf(_ordered[i] + s, 0.0, 1.0)
		if _idx_mouth_close >= 0 and _idx_jaw_open >= 0 and close > 0.0:
			var jaw := clampf(_ordered[_idx_jaw_open], 0.0, 1.0)
			_ordered[_idx_mouth_close] = minf(clampf(_ordered[_idx_mouth_close] + close, 0.0, 1.0), jaw)
	var look := gaze
	if _idle != null:
		look += _idle.drift * alive
		for expression: String in _idle.play:
			var idx: int = _name_index.get(expression, -1)
			if idx >= 0:
				_ordered[idx] += _idle.play[expression] * alive
		for side in 2:
			var blink_i := _eye_idx[side * 7]
			if blink_i >= 0:
				_ordered[blink_i] = maxf(_ordered[blink_i], _idle.blink)
	look = look.clampf(-LOOK, LOOK)
	var up_v := maxf(look.y, 0.0) / LOOK
	var down_v := maxf(-look.y, 0.0) / LOOK
	for side in 2:
		var base := side * 7
		var out := look.x if side == 0 else -look.x
		_add_idx(_eye_idx[base + 2], up_v)
		_add_idx(_eye_idx[base + 3], down_v)
		_add_idx(_eye_idx[base + 4], maxf(out, 0.0) / LOOK)
		_add_idx(_eye_idx[base + 5], maxf(-out, 0.0) / LOOK)
		# Lids already down have less way to go.
		var blink_i := _eye_idx[base]
		var shut := clampf(_ordered[blink_i] if blink_i >= 0 else 0.0, 0.0, 1.0)
		var open_share := 1.0 - shut
		_scale_idx(_eye_idx[base + 1], open_share)
		_scale_idx(_eye_idx[base + 2], open_share)
		_scale_idx(_eye_idx[base + 3], open_share)
		_scale_idx(_eye_idx[base + 6], open_share)
	_rig.pose(_ordered)
	for i in _eyes.size():
		_eyes[i].basis = Basis.from_euler(Vector3(deg_to_rad(-look.y), deg_to_rad(look.x), 0.0))
		# The shade the lids throw closes with them: the upper one comes down most of the way. In the turned eye's axes.
		var base := i * 7
		var blink_i := _eye_idx[base]
		var squint_i := _eye_idx[base + 1]
		var shut := (_ordered[blink_i] if blink_i >= 0 else 0.0) + 0.4 * (_ordered[squint_i] if squint_i >= 0 else 0.0)
		var lids: Array = _eye_measures[i]["lids"]
		var half: float = lids[1] * maxf(1.0 - shut, 0.1)
		var shade := Vector3(LID_SHADE, lids[0] - 0.8 * (lids[1] - half) - sin(deg_to_rad(look.y)), half)
		(_eyes[i].get_surface_override_material(0) as ShaderMaterial).set_shader_parameter("lid_shade", shade)


func _cache_indices() -> void:
	_name_index.clear()
	for i in _names.size():
		_name_index[_names[i]] = i
	_ordered.resize(_names.size())
	_ordered.fill(0.0)
	_idx_jaw_open = _name_index.get("jawOpen", -1)
	_idx_mouth_close = _name_index.get("mouthClose", -1)
	_eye_idx.resize(14)
	var suffixes := ["L", "R"]
	var keys := ["eyeBlink_", "eyeSquint_", "eyeLookUp_", "eyeLookDown_", "eyeLookOut_", "eyeLookIn_", "eyeWide_"]
	for s in 2:
		for k in 7:
			_eye_idx[s * 7 + k] = _name_index.get(keys[k] + suffixes[s], -1)


func _add_idx(idx: int, amount: float) -> void:
	if idx >= 0:
		_ordered[idx] += amount


func _scale_idx(idx: int, factor: float) -> void:
	if idx >= 0:
		_ordered[idx] *= factor


func _centre(eye: int) -> Vector3:
	return _vector(_eye_measures[eye]["centre"])


static func _vector(numbers: Array) -> Vector3:
	return Vector3(numbers[0], numbers[1], numbers[2])


static func _angles(way: Vector3) -> Vector2:
	return Vector2(rad_to_deg(atan2(way.x, way.z)), rad_to_deg(atan2(way.y, Vector2(way.x, way.z).length())))


func _material(slot: String, mesh: MeshInstance3D, measures: Dictionary) -> ShaderMaterial:
	if slot.begins_with("skin_"):
		var part := folder.path_join(slot.trim_prefix("skin_"))
		var skin := _shader("skin", {
			"albedo_texture": load(part + "_albedo.jpg"),
			"normal_texture": load(part + "_normal.png"),
			"surface_texture": load(part + "_surface.jpg"),
			"use_surface_texture": true,
			"profile": skin_profile if skin_profile >= 0 else int(measures.get("skin_profile", 0)),
			# The neck ends under the collar: its open rim looks as thin as an ear to a lamp behind it.
			"transmission": 1.2 if slot == "skin_face" else 0.0,
		})
		if ResourceLoader.exists(part + "_folds.png"):
			skin.set_shader_parameter("fold_texture", load(part + "_folds.png"))
			skin.set_shader_parameter("fold_strength", 1.0)
		return skin
	match slot:
		"eye":
			var eye: Dictionary = measures["eyes"][0 if mesh.name.begins_with("EyeL") else 1]
			var tint: Array = measures["iris_tint"]
			var white: Array = measures.get("sclera_tint", [1.0, 1.0, 1.0])
			return _shader("eye", {
				"tip": eye["tip"],
				"iris_radius": eye["iris"],
				"lid_shade": Vector3(LID_SHADE, eye["lids"][0], eye["lids"][1]),
				"iris_tint": iris_tint * Color(tint[0], tint[1], tint[2]),
				"sclera_tint": Color(white[0], white[1], white[2]),
				"iris_texture": kept("res://addons/aaa_character/textures/iris.png"),
				"sclera_texture": kept("res://addons/aaa_character/textures/sclera.jpg"),
			})
		"tears":
			return _shader("tears", {})
		"cloth":
			return _shader("cloth", {
				"albedo_tint": cloth_tint,
				"weave_normal": kept("res://addons/aaa_character/textures/knit_normal.png"),
				"weave_height": kept("res://addons/aaa_character/textures/knit_height.png"),
			})
	return _shader("mouth", {
		"enamel": slot == "teeth",
		"set_back": mesh.position,
	})


func _shader(shader: String, parameters: Dictionary) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = kept(SHADERS % shader)
	for key: String in parameters:
		material.set_shader_parameter(key, parameters[key])
	return material
