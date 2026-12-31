class_name AaaWardrobe
extends Node
## Puts clothes, hair and other things on a character and takes them off again.
##
## A part is a scene of its own, modelled on the same rig as the body: a coat with its own skeleton, glasses on a
## BoneAttachment3D, or a hat without any bones. Its meshes follow the body's bones with the same names. Bones that only
## the part has (the tail of a coat) are added to the body's skeleton, and stay there. The skin that parts cover is left
## out of the body.

signal put_on(slot: StringName, part: Node3D)
## After the part is as it was before.
signal taken_off(slot: StringName, part: Node3D)

## The body's skeleton, which everything worn follows.
@export var skeleton: Skeleton3D
## The skin that parts can hide. Not needed if no part hides any.
@export var body: MeshInstance3D

var _worn := {}  # slot -> {part, hides, undo: Array[Callable], holder}
var _whole: Mesh
var _trimmed: Mesh
var _cut := {}  # skins that have been hidden in part before: {whole: {what is hidden: trimmed}}


## Puts a part on. What the slot held before is taken off and freed.
## [param hides] is the skin it covers: for each surface of the body's mesh one byte per vertex, 1 if covered, or an empty
## array. Triangles with three covered corners are left out.
## [param bone] is for parts without bones: the bone they are fixed to, placed as they are modelled on the body at rest.
## Returns whether it worked. If not, nothing has changed.
func wear(slot: StringName, part: Node3D, hides: Array[PackedByteArray] = [], bone := &"") -> bool:
	if skeleton == null or part == null:
		push_error("AaaWardrobe: needs a skeleton and a part")
		return false
	if bone != &"" and skeleton.find_bone(bone) < 0:
		push_error("AaaWardrobe: the body has no bone %s" % bone)
		return false
	if not _fits_body(hides) or not _bones_known(part):
		return false
	var meshes := all_in(part, "MeshInstance3D").filter(func(mesh: MeshInstance3D) -> bool: return mesh.skin != null or _own_skeleton(mesh) != null)
	var attachments := all_in(part, "BoneAttachment3D").filter(func(node: BoneAttachment3D) -> bool: return node.get_parent() is Skeleton3D)
	if bone != &"" and not (meshes.is_empty() and attachments.is_empty()):
		push_error("AaaWardrobe: %s has bones of its own, so it can't be fixed to one" % part.name)
		return false
	for attachment: BoneAttachment3D in attachments:
		var rig := attachment.get_parent() as Skeleton3D
		if rig.find_bone(attachment.bone_name) < 0:
			push_error("AaaWardrobe: missing attachment bone '%s' on the part's skeleton" % attachment.bone_name)
			return false
	for other: StringName in slots():
		if worn(other) == part:
			take_off(other)
	var last := take_off(slot)
	if last != null:
		last.queue_free()

	var undo: Array[Callable] = [part.set_transform.bind(part.transform)]
	var own: Skeleton3D = null
	var skins := {}
	for mesh: MeshInstance3D in meshes:
		undo.append(_restore.bind(mesh, mesh.skin, mesh.skeleton))
		var rig := _own_skeleton(mesh)
		if rig != null:
			own = rig
			var key: Variant = mesh.skin if mesh.skin != null else rig
			if not skins.has(key):
				skins[key] = _named(mesh.skin if mesh.skin != null else rig.create_skin_from_rest_transforms(), rig)
			mesh.skin = skins[key]
	for attachment: BoneAttachment3D in attachments:
		own = attachment.get_parent()
		_add_bone(own, own.find_bone(attachment.bone_name))
	if own != null:  # Its rig goes where the body's is.
		part.transform = _within(part, own) if own.is_ancestor_of(part) else _within(own, part).affine_inverse()
	if part.get_parent() != null:
		part.get_parent().remove_child(part)
	for attachment: BoneAttachment3D in attachments:  # Outside the tree, or it goes on following its old skeleton too.
		undo.append(_release.bind(attachment, attachment.bone_name, attachment.transform))
		attachment.use_external_skeleton = true

	var holder: BoneAttachment3D = null
	if bone != &"":
		holder = BoneAttachment3D.new()
		skeleton.add_child(holder)
		holder.bone_name = bone
		part.transform = AaaBodySliders.built_rest(skeleton, skeleton.find_bone(bone)).affine_inverse() * part.transform
		holder.add_child(part)
	else:
		skeleton.add_child(part)
	for mesh: MeshInstance3D in meshes:
		mesh.skeleton = mesh.get_path_to(skeleton)
	for attachment: BoneAttachment3D in attachments:
		attachment.external_skeleton = attachment.get_path_to(skeleton)
		attachment.bone_name = attachment.bone_name  # Looks its number up again.
	_worn[slot] = {"part": part, "hides": hides, "undo": undo, "holder": holder}
	if not hides.is_empty():
		_hide_skin()
	put_on.emit(slot, part)
	return true


## Takes a part off and hands it back as it was, or null if the slot is empty. Free it, or keep it to wear again.
func take_off(slot: StringName) -> Node3D:
	if not _worn.has(slot):
		return null
	var entry: Dictionary = _worn[slot]
	var part := worn(slot)
	_worn.erase(slot)
	if part != null:
		if part.get_parent() != null:
			part.get_parent().remove_child(part)
		for action: Callable in entry.undo:
			action.call()
	if is_instance_valid(entry.holder):
		entry.holder.queue_free()
	if not entry.hides.is_empty():
		_hide_skin()
	if part != null:
		taken_off.emit(slot, part)
	return part


## The part in a slot, or null. Also null if something else freed the part; its skin shows again once the slot is taken
## off or used again.
func worn(slot: StringName) -> Node3D:
	return _worn[slot].part if _worn.has(slot) and is_instance_valid(_worn[slot].part) else null


func slots() -> Array:
	return _worn.keys()


## Gives the body another mesh, such as a lighter one, while things are worn. [param hides] is for each slot what
## [method wear] was given, now for the vertices of this mesh.
func change_body(mesh: Mesh, hides: Dictionary) -> void:
	for slot: StringName in _worn:
		if not _worn[slot].hides.is_empty():
			_worn[slot].hides = hides[slot]
	_trimmed = null
	body.mesh = mesh
	_hide_skin()


## The nodes of a type in a part, itself included.
static func all_in(part: Node, type: String) -> Array[Node]:
	var found := part.find_children("*", type, true, false)
	if part.is_class(type):
		found.push_front(part)
	return found


static func _own_skeleton(mesh: MeshInstance3D) -> Skeleton3D:
	return null if mesh.skeleton.is_empty() else mesh.get_node_or_null(mesh.skeleton) as Skeleton3D


func _bones_known(part: Node3D) -> bool:
	for mesh: MeshInstance3D in all_in(part, "MeshInstance3D"):
		if mesh.skin == null:
			continue
		var rig := _own_skeleton(mesh)
		for i in mesh.skin.get_bind_count():
			var bone := mesh.skin.get_bind_name(i)
			if rig != null:
				var at := rig.find_bone(bone) if bone != &"" else mesh.skin.get_bind_bone(i)
				if at < 0 or at >= rig.get_bone_count():
					push_error("AaaWardrobe: %s has an invalid bone for bind %d on its own skeleton" % [mesh.name, i])
					return false
			elif skeleton.find_bone(bone) < 0:
				push_error("AaaWardrobe: %s follows the bone '%s', which the body does not have" % [mesh.name, bone])
				return false
	return true


func _fits_body(hides: Array[PackedByteArray]) -> bool:
	if hides.is_empty():
		return true
	if body == null or body.mesh == null or hides.size() != body.mesh.get_surface_count():
		push_error("AaaWardrobe: the hidden skin needs a list for each surface of the body")
		return false
	var mesh := _whole if _trimmed != null and body.mesh == _trimmed else body.mesh
	if not mesh is ArrayMesh and not ClassDB.class_exists(&"TrimmedMesh"):
		push_error("AaaWardrobe: this engine can only hide parts of an ArrayMesh")
		return false
	for surface in hides.size():
		if not hides[surface].is_empty() and hides[surface].size() != _vertices(mesh, surface):
			push_error("AaaWardrobe: the hidden skin needs a byte for each vertex of the body's surface %d" % surface)
			return false
	return true


static func _vertices(mesh: Mesh, surface: int) -> int:
	if mesh is ArrayMesh:
		return mesh.surface_get_array_len(surface)  # Without reading the mesh back, which takes long.
	return mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX].size()


## The skin with the names of its bones, which the body is given if it lacks them.
func _named(skin: Skin, own: Skeleton3D) -> Skin:
	var named: Skin = skin.duplicate()
	for i in named.get_bind_count():
		var at := own.find_bone(named.get_bind_name(i)) if named.get_bind_name(i) != &"" else named.get_bind_bone(i)
		_add_bone(own, at)
		if at >= 0:
			named.set_bind_name(i, own.get_bone_name(at))
	return named


## Gives the body's skeleton a bone of the part's, and those above it, unless it has them.
func _add_bone(own: Skeleton3D, at: int) -> void:
	if at < 0 or skeleton.find_bone(own.get_bone_name(at)) >= 0:
		return
	var parent := own.get_bone_parent(at)
	_add_bone(own, parent)
	var added := skeleton.add_bone(own.get_bone_name(at))
	if parent >= 0:
		skeleton.set_bone_parent(added, skeleton.find_bone(own.get_bone_name(parent)))
	skeleton.set_bone_rest(added, own.get_bone_rest(at))
	skeleton.reset_bone_pose(added)


## A node's transform below [param top], whose own does not count.
static func _within(node: Node, top: Node) -> Transform3D:
	var transform := Transform3D.IDENTITY
	while node != top and node != null:
		if node is Node3D:
			transform = node.transform * transform
		node = node.get_parent()
	return transform


static func _restore(mesh: MeshInstance3D, skin: Skin, path: NodePath) -> void:
	mesh.skeleton = path
	mesh.skin = skin


static func _release(attachment: BoneAttachment3D, bone: String, transform: Transform3D) -> void:
	attachment.external_skeleton = NodePath()
	attachment.use_external_skeleton = false
	attachment.bone_name = bone
	attachment.transform = transform


func _hide_skin() -> void:
	if body == null:
		return
	if _trimmed == null or body.mesh != _trimmed:
		_whole = body.mesh
	if _whole == null:
		return
	var all: Array[PackedByteArray] = []
	for entry: Dictionary in _worn.values():
		if entry.hides.is_empty():
			continue
		all.resize(_whole.get_surface_count())
		for surface in entry.hides.size():
			all[surface] = _both(all[surface], entry.hides[surface])
	_trimmed = null if all.is_empty() else _cut_out(all)
	body.mesh = _whole if _trimmed == null else _trimmed


## Remembered, since a body that comes and goes changes its mesh often, and hiding takes long in some engines.
func _cut_out(hidden: Array[PackedByteArray]) -> Mesh:
	if not _cut.has(_whole):
		_cut[_whole] = {}
	var known: Dictionary = _cut[_whole]
	if not known.has(hidden):
		if known.size() >= 4:  # with and without a coat or a head
			known.erase(known.keys()[0])
		known[hidden] = trim(_whole, hidden)
	return known[hidden]


static func _both(a: PackedByteArray, b: PackedByteArray) -> PackedByteArray:
	if a.is_empty() or b.is_empty():
		return b if a.is_empty() else a
	var out := a.duplicate()
	for i in out.size():
		out[i] = a[i] | b[i]
	return out


## The mesh without the triangles whose corners are all hidden. With an engine that has TrimmedMesh, it shares the memory
## of the mesh. Otherwise it is a copy.
static func trim(mesh: Mesh, hidden: Array[PackedByteArray]) -> Mesh:
	if ClassDB.class_exists(&"TrimmedMesh"):
		var trimmed: Mesh = ClassDB.instantiate(&"TrimmedMesh")
		trimmed.set(&"source", mesh)
		trimmed.set(&"hidden_vertices", hidden)
		return trimmed
	var from := mesh as ArrayMesh
	if from == null:
		push_error("AaaWardrobe: this engine can only hide parts of an ArrayMesh")
		return mesh
	var surfaces: Array = from.get("_surfaces")  # As stored, so nothing is rounded again and levels of detail stay.
	for i in surfaces.size():
		var data: Dictionary = surfaces[i]
		if data.primitive != Mesh.PRIMITIVE_TRIANGLES or hidden[i].is_empty():
			continue
		var wide: bool = data.vertex_count > 65536
		var indices := PackedInt32Array(range(data.vertex_count))
		if data.has("index_data"):
			indices = _unpacked(data.index_data, wide)
		data.index_data = _without(indices, hidden[i], wide)
		data.index_count = data.index_data.size() / (4 if wide else 2)
		data.format |= Mesh.ARRAY_FORMAT_INDEX
		var levels: Array = data.get("lods", [])  # Pairs of an edge length and indices.
		for level in range(1, levels.size(), 2):
			levels[level] = _without(_unpacked(levels[level], wide), hidden[i], wide)
	var copy := ArrayMesh.new()
	copy.set("_blend_shape_names", from.get("_blend_shape_names"))
	copy.blend_shape_mode = from.blend_shape_mode
	copy.set("_surfaces", surfaces)
	copy.custom_aabb = from.custom_aabb
	return copy


static func _unpacked(bytes: PackedByteArray, wide: bool) -> PackedInt32Array:
	if wide:
		return bytes.to_int32_array()
	var out := PackedInt32Array()
	out.resize(bytes.size() / 2)
	for i in out.size():
		out[i] = bytes.decode_u16(i * 2)
	return out


static func _without(indices: PackedInt32Array, hidden: PackedByteArray, wide: bool) -> PackedByteArray:
	var kept := PackedInt32Array()
	for t in range(0, indices.size() - 2, 3):
		if not (hidden[indices[t]] and hidden[indices[t + 1]] and hidden[indices[t + 2]]):
			kept.append_array([indices[t], indices[t + 1], indices[t + 2]])
	if kept.is_empty():
		kept = [0, 0, 0]
	if wide:
		return kept.to_byte_array()
	var out := PackedByteArray()
	out.resize(kept.size() * 2)
	for i in kept.size():
		out.encode_u16(i * 2, kept[i])
	return out
