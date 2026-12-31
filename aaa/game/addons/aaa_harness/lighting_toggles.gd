extends RefCounted
## Switches one lighting feature of a running scene off and back on, for an A/B at one exposure (`aaa lighting-ab`).
##
## MANIFEST is the one list of lighting features the A/B knows: those with a switch, and those that still have none,
## with the reason. A new switch is a row here plus its case in _targets().
##
## Everything it changes is written down first (object, property, value), so restore() puts back exactly what was there.
## state() reads the scene afresh and knows nothing of that list: compare one from before with one from after.

## `settle_frames`: how many frames the feature needs to look right again after a switch, past the usual few.
const MANIFEST: Array[Dictionary] = [
	{"id": "baked_light", "feature": "R2", "label": "Baked lightmaps", "switch": "LightmapGI.light_data"},
	{"id": "probe_gi", "feature": "R4", "label": "Probe GI volumes", "switch": "ProbeGIVolume.visible",
			"settle_frames": 60},
	{"id": "sdfgi", "feature": "R3", "label": "SDFGI", "switch": "Environment.sdfgi_enabled", "settle_frames": 60},
	{"id": "voxel_gi", "feature": "R3", "label": "Voxel GI", "switch": "VoxelGI.visible"},
	{"id": "reflection_probes", "feature": "R6", "label": "Reflection probes", "switch": "ReflectionProbe.visible"},
	{"id": "shadows", "feature": "R5", "label": "Real-time shadows", "switch": "Light3D.shadow_enabled"},
	{"id": "ssr", "feature": "R6", "label": "Screen-space reflections", "switch": "Environment.ssr_enabled"},
	{"id": "ssao", "feature": "R1", "label": "Ambient occlusion", "switch": "Environment.ssao_enabled"},
	{"id": "ssil", "feature": "R3", "label": "Screen-space indirect light", "switch": "Environment.ssil_enabled"},
	{"id": "volumetric_fog", "feature": "R8", "label": "Volumetric fog",
			"switch": "Environment.volumetric_fog_enabled"},
	{"id": "contact_shadows", "feature": "R5", "label": "Contact shadows",
			"missing": "the fork's engine reads its project setting at start; needs a switch at run time"},
	{"id": "planar_reflections", "feature": "R6", "label": "Planar reflections",
			"missing": "AaaPlanarReflection writes to its receivers' materials; needs a switch that restores them"},
	{"id": "ray_tracing", "feature": "R7", "label": "Ray-traced reflections, shadows and occlusion",
			"missing": "needs ray-tracing hardware and one switch per effect"},
	{"id": "sun_shafts", "feature": "R8", "label": "Screen-space sun shafts",
			"missing": "a compositor effect; no switch yet"},
	{"id": "sky_light", "feature": "R9", "label": "Sky light and clouds",
			"missing": "no switch that keeps the sky drawn while its light is off"},
	{"id": "subsurface", "feature": "R12", "label": "Subsurface scattering",
			"missing": "set per material and in the project settings; no switch yet"},
	{"id": "light_profiles", "feature": "R15", "label": "Light cookies and IES profiles", "missing": "no switch yet"},
	{"id": "many_lights", "feature": "R16", "label": "Many-light sampling", "missing": "no switch yet"},
	{"id": "path_tracing", "feature": "R19", "label": "Real-time path tracing", "missing": "not built yet"},
]
const ENVIRONMENT_FLAGS: Dictionary[String, StringName] = {
	"sdfgi": &"sdfgi_enabled", "ssr": &"ssr_enabled", "ssao": &"ssao_enabled", "ssil": &"ssil_enabled",
	"volumetric_fog": &"volumetric_fog_enabled",
}
const NODE_CLASSES: Dictionary[String, String] = {
	"probe_gi": "ProbeGIVolume",  # the fork's engine only: stock Godot simply finds none
	"voxel_gi": "VoxelGI", "reflection_probes": "ReflectionProbe",
}
## What state() reads: every stored property of these nodes, and of the environments and camera attributes in use.
const STATE_CLASSES: Array[String] = [
	"Light3D", "LightmapGI", "ProbeGIVolume", "VoxelGI", "ReflectionProbe", "WorldEnvironment", "Camera3D",
]


## One changed property and what it held.
class Change:
	var target: Object
	var property: StringName
	var value: Variant

	func _init(changed: Object, name: StringName) -> void:
		target = changed
		property = name
		value = changed.get(name)

	func undo() -> void:
		if is_instance_valid(target):
			target.set(property, value)


var _tree: SceneTree
var _viewport: Viewport
var _off: Dictionary[String, Array] = {}  # by feature: the changes that switched it off
var _held: Array[Change] = []


func _init(viewport: Viewport) -> void:
	_viewport = viewport
	_tree = viewport.get_tree()


## The manifest for the scene as it is now. `status`: "available" (the scene uses it and it can be switched),
## "unused" (it has a switch, the scene does not use it) or "missing" (no switch exists).
func manifest() -> Array[Dictionary]:
	var rows: Array[Dictionary] = []
	for entry in MANIFEST:
		var row := entry.duplicate()
		if not entry.has("missing"):
			row["count"] = (_off[entry["id"]] if is_off(entry["id"]) else _targets(entry["id"])).size()
			row["settle_frames"] = entry.get("settle_frames", 0)
			row["status"] = "available" if row["count"] > 0 else "unused"
		else:
			row["status"] = "missing"
		rows.append(row)
	return rows


func has_switch(id: String) -> bool:
	return MANIFEST.any(func(entry: Dictionary) -> bool: return entry["id"] == id and not entry.has("missing"))


func is_off(id: String) -> bool:
	# What it switched may have gone with its level: then there is nothing left to switch back.
	if _off.has(id) and not _off[id].any(func(change: Change) -> bool: return is_instance_valid(change.target)):
		_off.erase(id)
	return _off.has(id)


## The features switched off now, by id.
func switched_off() -> Array[String]:
	var ids: Array[String] = []
	ids.assign(_off.keys().filter(is_off))
	ids.sort()
	return ids


## Switches a feature, and returns how many nodes or environments that changed (0: it already was that way).
func switch(id: String, on: bool) -> int:
	if on != is_off(id):
		return 0
	var changes: Array[Change] = []
	if on:
		changes.assign(_off[id])
		_undo(changes)
		_off.erase(id)
		return changes.size()
	for target in _targets(id):
		changes.append(target)
		target.target.set(target.property, null if id == "baked_light" else false)
	if not changes.is_empty():
		_off[id] = changes
	return changes.size()


## Freezes the exposure where it is: CameraAttributes auto exposure off, every one of `effects` (AaaAutoExposure) held.
## Returns how many are held.
func hold_exposure(effects: Array[CompositorEffect]) -> int:
	for effect in effects:
		_hold(effect, &"hold", true)
	for attributes in _attributes():
		if attributes.auto_exposure_enabled:
			_hold(attributes, &"auto_exposure_enabled", false)
	return _held.size()


## Puts back everything switched or held.
func restore() -> void:
	for id: String in _off.keys():
		switch(id, true)
	_undo(_held)
	_held.clear()


## A hash of the stored properties of every light, probe, lightmap, camera and environment and of `effects`, by path or
## instance, and whether the game is paused.
func state(effects: Array[CompositorEffect]) -> Dictionary[String, int]:
	var hashes: Dictionary[String, int] = {"paused": int(_tree.paused)}
	for effect in effects:
		hashes["effect %d" % effect.get_instance_id()] = _hash(effect)
	for type in STATE_CLASSES:
		for node in _tree.root.find_children("*", type, true, false):
			hashes[str(node.get_path())] = _hash(node)
	for environment in _environments():
		hashes["environment %d" % environment.get_instance_id()] = _hash(environment)
	for attributes in _attributes():
		hashes["attributes %d" % attributes.get_instance_id()] = _hash(attributes)
	return hashes


## What switching the feature off would change, as it is now (nothing is changed here).
func _targets(id: String) -> Array[Change]:
	var found: Array[Change] = []
	if ENVIRONMENT_FLAGS.has(id):
		for environment in _environments():
			if environment.get(ENVIRONMENT_FLAGS[id]):
				found.append(Change.new(environment, ENVIRONMENT_FLAGS[id]))
	elif NODE_CLASSES.has(id):
		for node: Node3D in _tree.root.find_children("*", NODE_CLASSES[id], true, false):
			if node.is_visible_in_tree():
				found.append(Change.new(node, &"visible"))
	elif id == "shadows":
		for light: Light3D in _tree.root.find_children("*", "Light3D", true, false):
			if light.is_visible_in_tree() and light.shadow_enabled:
				found.append(Change.new(light, &"shadow_enabled"))
	elif id == "baked_light":
		for lightmap: LightmapGI in _tree.root.find_children("*", "LightmapGI", true, false):
			if lightmap.light_data != null:
				found.append(Change.new(lightmap, &"light_data"))
	return found


func _hold(target: Object, property: StringName, value: bool) -> void:
	if not _held.any(func(change: Change) -> bool: return change.target == target):
		_held.append(Change.new(target, property))
	target.set(property, value)


static func _undo(changes: Array[Change]) -> void:
	for change in changes:
		change.undo()


## The world's environment and every camera's own, each once.
func _environments() -> Array[Environment]:
	var found: Array[Environment] = []
	var world := _viewport.find_world_3d()
	var all: Array = [world.environment if world != null else null]
	for camera: Camera3D in _tree.root.find_children("*", "Camera3D", true, false):
		all.append(camera.environment)
	for environment: Environment in all:
		if environment != null and environment not in found:
			found.append(environment)
	return found


## The world's camera attributes and every camera's own (view cameras too: captures use them), each once.
func _attributes() -> Array[CameraAttributes]:
	var found: Array[CameraAttributes] = []
	var world := _viewport.find_world_3d()
	var all: Array = [world.camera_attributes if world != null else null]
	for camera: Camera3D in _tree.root.find_children("*", "Camera3D", true, false):
		all.append(camera.attributes)
	for attributes: CameraAttributes in all:
		if attributes != null and attributes not in found:
			found.append(attributes)
	return found


static func _hash(object: Object) -> int:
	var values: Array = []
	for property in object.get_property_list():
		if property["usage"] & PROPERTY_USAGE_STORAGE:
			var value: Variant = object.get(property["name"])
			# A resource counts as which one it is: its own content is not what a switch replaces.
			values.append([property["name"], value.get_instance_id() if value is Object else value])
	return hash(values)
