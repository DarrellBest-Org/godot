@tool
class_name AaaTreeStand
extends Node3D
## A stand of trees or bushes: seeded picks from `models`, scattered over a rectangle on this node's XZ plane with a
## minimum spacing, outside the `keep_out` boxes. Every surface whose material name contains `leaf_material` gets the
## foliage add-on's leaf shader (alpha cut, light through the blade, wind) with the model's own textures. Instances are
## built at _ready and when a property changes, and are not saved with the scene. Models come from `aaa foliage-reduce`.
##
## With `far_models` (impostors from `aaa impostor`), a tree hands over to its impostor at `far_radii` times its own
## size, so big trees keep their mesh for longer than bushes. AaaQuality shortens that distance on lower presets.

const LEAF_SHADER := preload("res://addons/aaa_foliage/shaders/leaf.gdshader")
const FRUIT_SHADER := preload("res://addons/aaa_foliage/shaders/fruit.gdshader")
const BARK_SHADER := preload("res://addons/aaa_foliage/shaders/bark.gdshader")
const BARK_CUTOUT_SHADER := preload("res://addons/aaa_foliage/shaders/bark_cutout.gdshader")
const TWIGS_SHADER := preload("res://addons/aaa_foliage/shaders/twigs.gdshader")
## What the bark shaders read from the imported material, by the same names.
const BARK_PARAMETERS: Array[StringName] = [&"albedo_texture", &"normal_texture", &"normal_scale", &"roughness",
	&"uv1_scale", &"uv1_offset"]
const TRIES_PER_TREE := 40

@export var models: Array[PackedScene] = []:
	set(value):
		models = value
		_queue()
## Optional lighter middle-distance scene for each model (`aaa grow-tree --mid`), in the same order; empty: near hands
## straight over to `far_models`. Free when unused: no extra nodes, materials or per-frame work.
@export var mid_models: Array[PackedScene] = []:
	set(value):
		mid_models = value
		_queue()
## Where a tree hands over from its near mesh to its middle-distance mesh, in radii of its bounding sphere, on HIGH.
@export_range(1.0, 40.0, 0.5) var mid_radii := 5.0:
	set(value):
		mid_radii = value
		quality_changed()
## The impostor scene of each model, in the same order (`aaa impostor`); empty: the mesh at every distance.
@export var far_models: Array[PackedScene] = []:
	set(value):
		far_models = value
		_queue()
## Where a tree becomes its impostor, in radii of its own bounding sphere, on the highest quality preset.
@export_range(1.0, 60.0, 0.5) var far_radii := 12.0:
	set(value):
		far_radii = value
		quality_changed()
## Where cameras can be, in world space, for a stand seen from a closed place (a hall's windows). An impostor that the
## preset's swap distance puts out of sight from everywhere in it is not built, which saves its pipelines. An empty box:
## anywhere. A camera outside the box keeps seeing the mesh.
@export var viewers := AABB():
	set(value):
		viewers = value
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
## Material name substring for cut-out fruit surfaces (berries, umbels): alpha-scissor, repeat_disable, no green tint.
@export var fruit_material := "fruit"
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
## How much of the crown's own shade on the sky's light counts, near and far. It is in the second UVs of a grown tree
## (`aaa grow-tree`) and changes nothing on a model without them; set 0 for a model that uses them for something else.
@export_range(0.0, 1.0, 0.05) var crown_shade := 1.0:
	set(value):
		crown_shade = value
		_queue()
@export_range(0.0, 0.2, 0.001) var wind_amplitude := 0.012:
	set(value):
		wind_amplitude = value
		_queue()

const TINT_STEPS := 4
## The handover is a dissolve over this share of the distance, either side (lod_dissolve.gdshaderinc).
const FAR_MARGIN := 0.1
## Metres: past any camera's far plane.
const NEVER := 1.0e6
## A leaf's upper face is waxed: it mirrors the sky at a slant and glints in the sun.
const LEAF_ROUGHNESS := 0.45
const LEAF_SPECULAR := 0.5
## How far a sprig's glints spread once its leaves are a pixel or two wide: fitted so that a toyon at its swap distance
## sends back the light the same tree does drawn three times larger, within 6 %.
const LEAF_FACING_SPREAD := 0.03
## The least a leaf you see may face you, as the cosine: a crown's normals are bent round, and those bent past its edge
## mirrored the sky in full, as grey-blue cards all over its shaded side.
const LEAF_LEAST_FACING := 0.35
## A tree's cards are sprigs of many leaves: past the first metres, as many pixels are drawn as the leaves cover.
const LEAF_CUT_SPREAD := 1.0
## Lone leaves blend away between an impostor's four pictures; cut with a full spread, this keeps the crown's cover within 2 %.
const FAR_CUT := 0.55
## The impostor's cut varies this much from texel to texel, and its nearest frame wins this hard over its neighbours:
## a crown keeps its gaps and its leaf grain past the swap (measured in docs/features/G2-impostors-and-far-detail.md).
const FAR_CUT_SPREAD := 1.0
const FAR_FOCUS := 4.0
## How light dies inside a far crown, per radius of it, all of it in flecks as the sun comes through leaves, for an
## impostor that does not bring its own (`aaa impostor --shade-density`). With the sun in front or behind, nine grown trees
## come within 12 % of their mesh's light, but for two with the sun behind: the alder 16 % over, the toyon 25 %.
const FAR_SHADE_DENSITY := 4.5
const FAR_SHADE_FLECKS := 1.0
## How much the spread of a far pixel's leaves softens its light.
const FAR_NORMAL_SPREAD := 0.8

var _entries: Array[Array] = []
var _trees: Array[Node3D] = []
var _mid: Array[Node3D] = []
var _mid_gates: Array[MeshInstance3D] = []  # hides tree i's near mesh past its mid_distance
var _far: Array[MeshInstance3D] = []
var _gates: Array[MeshInstance3D] = []  # hides tree i's mesh past its swap distance
var _materials: Dictionary[String, ShaderMaterial] = {}
var _queued := false


func _ready() -> void:
	add_to_group(AaaQuality.QUALITY_GROUP)
	set_notify_transform(true)
	_build()


func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSFORM_CHANGED:
		quality_changed()  # the shaders hold each tree's middle in world space


## How far from the camera tree `index` of placements() becomes its impostor, metres; INF without one.
func swap_distance(index: int) -> float:
	if index >= _gates.size() or _gates[index] == null:
		return INF
	return _gates[index].get_meta(&"radius") * far_radii * float(AaaQuality.value("foliage_distance"))


## How far from the camera tree `index` of placements() hands over to its middle-distance mesh, metres; INF without one.
func mid_distance(index: int) -> float:
	if index >= _mid_gates.size() or _mid_gates[index] == null:
		return INF
	return _mid_gates[index].get_meta(&"radius") * mid_radii * float(AaaQuality.value("foliage_distance"))


## The point swap_distance() or mid_distance() is measured to, in world space: the middle of the tree, not its foot.
func swap_point(index: int) -> Vector3:
	if index < 0:
		return global_position
	if index < _gates.size() and _gates[index] != null:
		return _gates[index].global_position
	if index < _mid_gates.size() and _mid_gates[index] != null:
		return _mid_gates[index].global_position
	if index < _trees.size() and _trees[index] != null:
		return _trees[index].global_position
	return global_position


## AaaQuality calls this when a preset is applied.
func quality_changed() -> void:
	for i in _trees.size():
		var far_gate := _gates[i]
		var mid_gate := _mid_gates[i]
		if far_gate == null and mid_gate == null:
			continue
		var far_dist := swap_distance(i)
		var mid_dist := mid_distance(i)
		var center := swap_point(i)
		var far_wanted := far_gate != null and _seen_from_afar(center, far_dist * (1.0 - FAR_MARGIN))
		var mid_limit := far_dist * (1.0 - FAR_MARGIN) if far_wanted else NEVER
		var mid_end := far_dist * (1.0 + FAR_MARGIN) if far_wanted else NEVER
		var mid_wanted := (
			mid_gate != null
			and mid_dist * (1.0 + FAR_MARGIN) < mid_limit
			and _seen_in_band(center, mid_dist * (1.0 - FAR_MARGIN), mid_end)
		)
		if mid_wanted and _mid[i] == null:
			_mid[i] = _add_mid(_entries[i], far_gate)
		elif not mid_wanted and _mid[i] != null:
			_mid[i].queue_free()
			_mid[i] = null
		if far_wanted and _far[i] == null:
			_far[i] = _add_far(_entries[i])
		elif not far_wanted and _far[i] != null:
			_far[i].queue_free()
			_far[i] = null
		if mid_gate != null:
			mid_gate.visibility_range_begin = (
				mid_dist * (1.0 + FAR_MARGIN) if mid_wanted else (far_dist * (1.0 + FAR_MARGIN) if far_wanted else NEVER)
			)
			if mid_wanted:
				var mid_begin := maxf(mid_dist * (1.0 - FAR_MARGIN) - float(mid_gate.get_meta(&"radius")), 0.01)
				for part: GeometryInstance3D in _parts(_mid[i]):
					part.visibility_range_begin = mid_begin
		if far_gate != null:
			if far_wanted:
				_far[i].visibility_range_begin = maxf(far_dist * (1.0 - FAR_MARGIN) - float(far_gate.get_meta(&"radius")), 0.01)
			far_gate.visibility_range_begin = far_dist * (1.0 + FAR_MARGIN) if far_wanted else NEVER
		# Complementary dithered dissolve across both near->mid and mid->far: no two tiers draw at 100% together.
		var far_dissolve := Vector4(center.x, center.y, center.z, far_dist if far_wanted else 0.0)
		var near_dissolve := Vector4(center.x, center.y, center.z, mid_dist) if mid_wanted else far_dissolve
		for part: GeometryInstance3D in _parts(_trees[i]):
			part.set_instance_shader_parameter(&"dissolve", near_dissolve)
			part.set_instance_shader_parameter(&"dissolve_in", 0.0)
		if mid_wanted:
			for part: GeometryInstance3D in _parts(_mid[i]):
				part.set_instance_shader_parameter(&"dissolve", far_dissolve)
				part.set_instance_shader_parameter(&"dissolve_in", mid_dist)
		if far_wanted:
			_far[i].set_instance_shader_parameter(&"dissolve", far_dissolve)


## Whether some camera position is farther than `distance` from `point`.
func _seen_from_afar(point: Vector3, distance: float) -> bool:
	if not viewers.has_volume():
		return true
	for corner in 8:
		if viewers.get_endpoint(corner).distance_to(point) > distance:
			return true
	return false


## Whether some camera position lies in the distance band `(near_dist, far_dist)` from `point`.
func _seen_in_band(point: Vector3, near_dist: float, far_dist: float) -> bool:
	if not viewers.has_volume():
		return true
	var min_d := point.clamp(viewers.position, viewers.end).distance_to(point)
	if min_d >= far_dist:
		return false
	return _seen_from_afar(point, near_dist)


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
	for mid in _mid:
		if mid != null:
			mid.queue_free()
	for mid_gate in _mid_gates:
		if mid_gate != null:
			mid_gate.queue_free()
	for far in _far:
		if far != null:
			far.queue_free()
	for gate in _gates:
		if gate != null:
			gate.queue_free()
	_trees.clear()
	_mid.clear()
	_mid_gates.clear()
	_gates.clear()
	_far.clear()
	_materials.clear()
	_entries = placements()
	for entry in _entries:
		var tree := models[entry[1]].instantiate() as Node3D
		add_child(tree, false, Node.INTERNAL_MODE_FRONT)
		tree.transform = entry[0]
		_trees.append(tree)
		var gate := _add_gate(entry)
		var mid_gate := _add_mid_gate(entry, gate, tree)
		_gates.append(gate)
		_mid_gates.append(mid_gate)
		_mid.append(null)  # quality_changed() builds those that can be seen
		_far.append(null)
		var near_parent := mid_gate if mid_gate != null else gate
		_configure_parts(tree, entry[2], near_parent, near_parent != null)
	quality_changed()


func _configure_parts(tree: Node3D, tint_step: int, parent_gate: MeshInstance3D, has_lod: bool) -> void:
	for part: MeshInstance3D in _parts(tree):
		part.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		part.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast_shadows
			else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
		if parent_gate != null:
			part.visibility_parent = part.get_path_to(parent_gate)
		for surface in part.mesh.get_surface_count():
			var material := part.mesh.surface_get_material(surface)
			if material is not BaseMaterial3D:
				continue
			if leaf_material in material.resource_name:
				part.set_surface_override_material(surface, _leaves(material, tint_step))
			elif fruit_material in material.resource_name:
				part.set_surface_override_material(surface, _fruit(material))
			elif has_lod:
				part.set_surface_override_material(surface, _bark(material))


func _parts(tree: Node3D) -> Array[Node]:
	var parts: Array[Node] = tree.find_children("*", "MeshInstance3D", true, false)
	if tree is MeshInstance3D:
		parts.append(tree)
	return parts


## The middle-distance scene of an entry of placements(), or null.
func _mid_model(entry: Array) -> PackedScene:
	return mid_models[entry[1]] if entry[1] < mid_models.size() else null


## The impostor scene of an entry of placements(), or null.
func _far_model(entry: Array) -> PackedScene:
	return far_models[entry[1]] if entry[1] < far_models.size() else null


## A gate node that hides the near mesh past mid_distance(), or null when no mid_model is set (free when unused).
func _add_mid_gate(entry: Array, far_gate: MeshInstance3D, near_tree: Node3D) -> MeshInstance3D:
	if _mid_model(entry) == null:
		return null
	var gate := MeshInstance3D.new()
	gate.mesh = ArrayMesh.new()
	gate.custom_aabb = AABB(Vector3.ONE * -0.005, Vector3.ONE * 0.01)
	add_child(gate, false, Node.INTERNAL_MODE_FRONT)
	if far_gate != null:
		gate.position = far_gate.position
		gate.set_meta(&"radius", far_gate.get_meta(&"radius"))
		return gate
	var placed: Transform3D = entry[0]
	var box := AABB()
	var first := true
	for part: MeshInstance3D in _parts(near_tree):
		var part_box := _local_to(part, near_tree) * part.get_aabb()
		box = part_box if first else box.merge(part_box)
		first = false
	gate.position = placed * box.get_center()
	gate.set_meta(&"radius", maxf(box.size.length() * 0.5 * placed.basis.get_scale().x, 0.1))
	return gate


## Transform from `node`'s local space to its ancestor `root_node`'s local space.
func _local_to(node: Node3D, root_node: Node3D) -> Transform3D:
	var xform := Transform3D.IDENTITY
	var cur: Node3D = node
	while cur != null and cur != root_node:
		xform = cur.transform * xform
		cur = cur.get_parent() as Node3D
	return xform


## The middle-distance mesh of one placed tree, sharing the stand's leaf, fruit and bark materials.
func _add_mid(entry: Array, far_gate: MeshInstance3D) -> Node3D:
	var mid := _mid_model(entry).instantiate() as Node3D
	add_child(mid, false, Node.INTERNAL_MODE_FRONT)
	mid.transform = entry[0]
	_configure_parts(mid, entry[2], far_gate, true)
	return mid


## A node that draws nothing, in the middle of a tree that has an impostor (else null): the mesh's parts have it as their
## visibility parent, so they all go at one distance, measured to one point, whatever their own boxes are.
func _add_gate(entry: Array) -> MeshInstance3D:
	if _far_model(entry) == null:
		return null
	var far := _far_model(entry).instantiate() as MeshInstance3D
	var source := far.mesh.surface_get_material(0) as ShaderMaterial
	far.free()
	var placed: Transform3D = entry[0]
	var gate := MeshInstance3D.new()
	gate.mesh = ArrayMesh.new()
	gate.custom_aabb = AABB(Vector3.ONE * -0.005, Vector3.ONE * 0.01)
	add_child(gate, false, Node.INTERNAL_MODE_FRONT)
	gate.position = placed * (source.get_shader_parameter(&"center") as Vector3)
	gate.set_meta(&"radius", float(source.get_shader_parameter(&"radius")) * placed.basis.get_scale().x)
	return gate


## The impostor of one placed tree. It is lit, tinted and shadowed like the leaves of the mesh it replaces.
func _add_far(entry: Array) -> MeshInstance3D:
	var far := _far_model(entry).instantiate() as MeshInstance3D
	var source := far.mesh.surface_get_material(0) as ShaderMaterial
	var key := "far_%d_%d" % [entry[1], entry[2]]
	if not _materials.has(key):
		var material := source.duplicate() as ShaderMaterial
		material.set_shader_parameter(&"leaf_tint", tint_a.lerp(tint_b, float(entry[2]) / float(TINT_STEPS - 1)))
		material.set_shader_parameter(&"leaf_transmission", transmission)
		material.set_shader_parameter(&"crown_shade", crown_shade)
		material.set_shader_parameter(&"alpha_scissor", FAR_CUT)
		material.set_shader_parameter(&"cut_spread", FAR_CUT_SPREAD)
		material.set_shader_parameter(&"frame_focus", FAR_FOCUS)
		material.set_shader_parameter(&"roughness", LEAF_ROUGHNESS)
		material.set_shader_parameter(&"specular", LEAF_SPECULAR)
		material.set_shader_parameter(&"least_facing", LEAF_LEAST_FACING)
		material.set_shader_parameter(&"normal_spread", FAR_NORMAL_SPREAD)
		material.set_shader_parameter(&"dissolve_margin", FAR_MARGIN)
		material.set_shader_parameter(&"self_shadow", 1.0 if cast_shadows else 0.0)
		if not source.get_shader_parameter(&"self_shadow_density"):
			material.set_shader_parameter(&"self_shadow_density", FAR_SHADE_DENSITY)
		material.set_shader_parameter(&"self_shadow_flecks", FAR_SHADE_FLECKS)
		_materials[key] = material
	far.material_override = _materials[key]
	far.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	far.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast_shadows
		else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
	add_child(far, false, Node.INTERNAL_MODE_FRONT)
	far.transform = entry[0]
	return far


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
		material.set_shader_parameter(&"crown_shade", crown_shade)
		material.set_shader_parameter(&"cut_spread", LEAF_CUT_SPREAD)
		material.set_shader_parameter(&"roughness", LEAF_ROUGHNESS)
		material.set_shader_parameter(&"specular", LEAF_SPECULAR)
		material.set_shader_parameter(&"least_facing", LEAF_LEAST_FACING)
		material.set_shader_parameter(&"facing_spread", LEAF_FACING_SPREAD)
		material.set_shader_parameter(&"dissolve_margin", FAR_MARGIN)
		_materials[key] = material
	return _materials[key]


## Cut-out fruit clusters (berries, umbels): alpha-scissor, repeat_disable, crown shade and LOD dissolve, no leaf tint.
func _fruit(source: BaseMaterial3D) -> ShaderMaterial:
	var key := "fruit_%d" % source.get_instance_id()
	if not _materials.has(key):
		var material := ShaderMaterial.new()
		material.shader = FRUIT_SHADER
		material.set_shader_parameter(&"albedo", source.albedo_color)
		material.set_shader_parameter(&"albedo_texture", source.albedo_texture)
		material.set_shader_parameter(&"normal_texture", source.normal_texture)
		material.set_shader_parameter(&"normal_scale", source.normal_scale)
		material.set_shader_parameter(&"roughness", source.roughness)
		material.set_shader_parameter(&"specular", source.metallic_specular)
		material.set_shader_parameter(&"crown_shade", crown_shade)
		material.set_shader_parameter(&"dissolve_margin", FAR_MARGIN)
		_materials[key] = material
	return _materials[key]


## The model's own bark or twigs, able to dissolve across LOD handovers.
func _bark(source: BaseMaterial3D) -> ShaderMaterial:
	var key := "bark_%d" % source.get_instance_id()
	if not _materials.has(key):
		var material := ShaderMaterial.new()
		if source.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED:
			material.shader = BARK_SHADER
		elif source.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
			material.shader = BARK_CUTOUT_SHADER
		else:
			material.shader = TWIGS_SHADER
		for parameter in BARK_PARAMETERS:
			material.set_shader_parameter(parameter, source.get(parameter))
		material.set_shader_parameter(&"albedo", source.albedo_color)
		material.set_shader_parameter(&"specular", source.metallic_specular)
		material.set_shader_parameter(&"crown_shade", crown_shade)
		material.set_shader_parameter(&"dissolve_margin", FAR_MARGIN)
		_materials[key] = material
	return _materials[key]
