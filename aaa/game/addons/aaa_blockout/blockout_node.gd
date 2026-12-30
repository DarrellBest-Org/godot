@tool
class_name AaaBlockout
extends Node3D
## Editor-time level blockout node backed by `AaaBlockoutMesh`.
##
## Zero runtime overhead when unused: no autoload, no `_process` or `_physics_process`, and no per-frame allocation.
## Rebuilds its internal preview mesh and optional debug wireframe strictly on demand when geometry or `debug_view`
## changes. Export plugins and `aaa blockout bake` strip or convert this node so nothing of the tool ships in a game.

const BlockoutMesh := preload("res://addons/aaa_blockout/blockout_mesh.gd")
const GRID_SHADER := preload("res://addons/aaa_blockout/blockout_grid.gdshader")
const ADDON_PREFIX := "res://addons/aaa_blockout/"

## Emitted after geometry has been mutated and the preview mesh updated.
signal mesh_changed()

## Persisted canonical binary geometry (`AaaBlockoutMesh.serialize_bytes()`).
@export var mesh_bytes: PackedByteArray = PackedByteArray():
	set(value):
		mesh_bytes = value
		if _syncing_bytes:
			return
		_mesh = BlockoutMesh.new()
		_mesh.grid_snap = grid_snap
		if not mesh_bytes.is_empty():
			_mesh.deserialize_bytes(mesh_bytes)
		if is_inside_tree():
			rebuild_preview()

## Grid snap step in metres used by editor tools (0.0 disables snapping).
@export_range(0.0, 4.0, 0.05) var grid_snap := 0.25:
	set(value):
		grid_snap = maxf(0.0, value) if is_finite(value) else 0.0
		if _mesh != null:
			_mesh.grid_snap = grid_snap

## Lightmap UV2 texel size in metres used when baking this blockout.
@export_range(0.02, 2.0, 0.02) var lightmap_texel_size := 0.1:
	set(value):
		lightmap_texel_size = clampf(value, 0.02, 2.0) if is_finite(value) else 0.1

## On-demand wireframe + outward face-normal overlay (zero per-frame work).
@export var debug_view := false:
	set(value):
		debug_view = value
		if is_inside_tree():
			_sync_debug_overlay()

var _mesh: AaaBlockoutMesh = BlockoutMesh.new()
var _preview: MeshInstance3D = null
var _debug_wire: MeshInstance3D = null
var _grid_material: ShaderMaterial = null
var _wire_material: StandardMaterial3D = null
var _selected_face := -1
var _rebuild_count := 0
var _syncing_bytes := false


func _init() -> void:
	set_process(false)
	set_physics_process(false)
	add_to_group(&"aaa_blockout")


func _enter_tree() -> void:
	set_process(false)
	set_physics_process(false)
	if _mesh == null:
		_mesh = BlockoutMesh.new()
	_mesh.grid_snap = grid_snap
	if not mesh_bytes.is_empty() and _mesh.cell_count() == 0:
		_mesh.deserialize_bytes(mesh_bytes)
	rebuild_preview()


func _exit_tree() -> void:
	_selected_face = -1
	if is_instance_valid(_debug_wire):
		_debug_wire.visible = false


## Returns the underlying `AaaBlockoutMesh` instance (never null).
func get_blockout_mesh() -> AaaBlockoutMesh:
	if _mesh == null:
		_mesh = BlockoutMesh.new()
		_mesh.grid_snap = grid_snap
		if not mesh_bytes.is_empty():
			_mesh.deserialize_bytes(mesh_bytes)
	return _mesh


## Number of preview rebuilds performed on this node (used by tests to verify zero idle work).
func get_rebuild_count() -> int:
	return _rebuild_count


## Currently highlighted face index in the debug overlay (-1 = none).
func get_selected_face() -> int:
	return _selected_face


## Sets the highlighted face index and refreshes the debug wireframe (hiding it when deselected and `debug_view` is off).
func set_selected_face(face_idx: int) -> void:
	if _selected_face == face_idx:
		return
	_selected_face = face_idx
	if is_inside_tree():
		_sync_debug_overlay()


## Applies a serialized `PackedByteArray` snapshot (used by editor Undo/Redo for byte-identical restore).
func apply_bytes(data: PackedByteArray) -> bool:
	var target := get_blockout_mesh()
	if data.is_empty():
		target.clear()
		_selected_face = -1
		_syncing_bytes = true
		mesh_bytes = PackedByteArray()
		_syncing_bytes = false
		if is_inside_tree():
			rebuild_preview()
		mesh_changed.emit()
		return true
	if not target.deserialize_bytes(data):
		return false
	_selected_face = -1
	_syncing_bytes = true
	mesh_bytes = target.serialize_bytes()
	_syncing_bytes = false
	if is_inside_tree():
		rebuild_preview()
	mesh_changed.emit()
	return true


## Commits current `_mesh` geometry into `mesh_bytes`, updates the preview mesh, and emits `mesh_changed`.
func sync_from_mesh() -> void:
	var target := get_blockout_mesh()
	_syncing_bytes = true
	mesh_bytes = target.serialize_bytes()
	_syncing_bytes = false
	if is_inside_tree():
		rebuild_preview()
	mesh_changed.emit()


## Rebuilds the internal preview `MeshInstance3D` (and debug overlay when enabled). Never runs per frame.
func rebuild_preview() -> void:
	var target := get_blockout_mesh()
	_ensure_preview_node()
	var built := target.build_array_mesh(false, lightmap_texel_size)
	if built.get_surface_count() > 0:
		built.surface_set_material(0, _get_grid_material())
	_preview.mesh = built
	_rebuild_count += 1
	_sync_debug_overlay()


## Builds a standalone baked `MeshInstance3D` with collision (`StaticBody3D` + `ConcavePolygonShape3D`),
## non-overlapping lightmap UV2, `GI_MODE_STATIC`, and level-metre UV1.
func bake_to_node(node_name: String = "") -> MeshInstance3D:
	return build_baked_mesh_instance(get_blockout_mesh(), node_name if not node_name.is_empty() else String(name),
			lightmap_texel_size)


## Builds one baked `MeshInstance3D` from any `AaaBlockoutMesh` with collision, lightmap UVs and level metres.
static func build_baked_mesh_instance(source_mesh: AaaBlockoutMesh, node_name: String = "BakedBlockout",
		texel_size: float = 0.1) -> MeshInstance3D:
	var safe_texel := clampf(texel_size, 0.02, 2.0) if is_finite(texel_size) else 0.1
	var array_mesh := source_mesh.build_array_mesh(true, safe_texel)
	# Embed an inline Shader copy (empty resource_path) so baked scenes carry zero dependency on addons/aaa_blockout/.
	var inline_shader := Shader.new()
	inline_shader.code = GRID_SHADER.code
	var mat := ShaderMaterial.new()
	mat.shader = inline_shader
	if array_mesh.get_surface_count() > 0:
		array_mesh.surface_set_material(0, mat)

	var mi := MeshInstance3D.new()
	mi.name = node_name
	mi.mesh = array_mesh
	mi.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	mi.set_meta(&"aaa_blockout_baked", true)
	mi.set_meta(&"aaa_blockout_texel_size", safe_texel)
	mi.set_meta(&"aaa_blockout_faces", source_mesh.face_count())

	var col_faces := source_mesh.build_collision_faces()
	var body := StaticBody3D.new()
	body.name = "Collision"
	var shape_node := CollisionShape3D.new()
	shape_node.name = "Shape"
	var concave := ConcavePolygonShape3D.new()
	concave.set_faces(col_faces)
	shape_node.shape = concave
	body.add_child(shape_node)
	mi.add_child(body)
	return mi


## Merges all `AaaBlockout` nodes under `scene_root` (or the single node at `target_node_path`) into ONE baked
## `MeshInstance3D` with collision, lightmap UVs and level metres, removes the source `AaaBlockout` nodes, and
## sets `owner = scene_root` on the baked hierarchy so `PackedScene.pack(scene_root)` persists it cleanly.
static func bake_scene_blockouts(scene_root: Node, texel_size: float = 0.1,
		target_node_path: String = "") -> Dictionary:
	if scene_root == null or not is_instance_valid(scene_root):
		return {"ok": false, "error": "scene_root is null"}
	if not is_finite(texel_size) or texel_size <= 0.0:
		return {"ok": false, "error": "texel_size must be positive and finite"}

	var sources: Array[AaaBlockout] = []
	if not target_node_path.is_empty():
		var picked := scene_root.get_node_or_null(NodePath(target_node_path))
		if picked == null or not (picked is AaaBlockout):
			return {"ok": false, "error": "no AaaBlockout node at %s" % target_node_path}
		if not _is_owned_by_scene(picked, scene_root):
			return {"ok": false, "error": "AaaBlockout '%s' belongs to an instanced sub-scene; bake that scene instead" % target_node_path}
		sources.append(picked as AaaBlockout)
	else:
		_collect_blockouts(scene_root, scene_root, sources)
	if sources.is_empty():
		return {"ok": false, "error": "scene contains no AaaBlockout nodes"}

	# Validate root ownership before allocating any baked nodes so errors never leak orphans.
	for node in sources:
		if node == scene_root:
			return {"ok": false, "error": "AaaBlockout cannot be the scene root when baking in place"}

		# Removing a parent would also free any unselected blockout and its props.
		var nested: Array[Node] = []
		_collect_blockout_nodes_untyped(node, nested)
		if nested.size() > 1:
			return {"ok": false, "error": "Bake nested blockouts individually, deepest first."}

	var merged := BlockoutMesh.new()
	var merged_any := false
	for node in sources:
		var rel_xform := _relative_transform(scene_root, node)
		var src_mesh := node.get_blockout_mesh()
		if src_mesh.cell_count() > 0:
			if not merged.merge_from(src_mesh, rel_xform):
				return {"ok": false, "error": "failed to merge blockout '%s' (invalid transform)" % node.name}
			merged_any = true
	if not merged_any:
		return {"ok": false, "error": "blockout nodes contain no geometry"}

	var out_name := String(sources[0].name) if sources.size() == 1 else "BakedBlockout"
	var baked := build_baked_mesh_instance(merged, out_name, texel_size)
	var manifold := merged.validate_manifold()
	var uv2_check := BlockoutMesh.validate_uv2(baked.mesh as ArrayMesh)
	var digest := merged.sha256()

	# Reparent non-blockout children to keep lights/markers/props intact, then remove & free source blockouts.
	var source_count := sources.size()
	for node in sources:
		if not is_instance_valid(node):
			continue
		var parent := node.get_parent()
		if parent != null:
			_reparent_non_blockout_children(node, parent)
			parent.remove_child(node)
		node.free()

	scene_root.add_child(baked)
	_set_owner_recursive(baked, scene_root)

	var body := baked.get_node(^"Collision") as StaticBody3D
	var shape_node := body.get_node(^"Shape") as CollisionShape3D
	var col_faces := (shape_node.shape as ConcavePolygonShape3D).get_faces()
	@warning_ignore("integer_division")
	var col_tris := col_faces.size() / 3
	return {
		"ok": true,
		"baked_node": String(scene_root.get_path_to(baked)),
		"source_count": source_count,
		"faces": int(manifold["exposed_faces"]),
		"triangles": int(manifold["triangle_count"]),
		"vertices": int(manifold["vertex_count"]),
		"collision_triangles": col_tris,
		"closed": bool(manifold["closed"]),
		"manifold": bool(manifold["manifold"]),
		"outward": bool(manifold["outward"]),
		"uv2_ok": bool(uv2_check["ok"]),
		"lightmap_size_hint": uv2_check.get("lightmap_size_hint", [0, 0]),
		"max_uv_metre_error": float(manifold["max_uv_metre_error"]),
		"signed_volume": float(manifold["signed_volume"]),
		"surface_area": float(manifold["surface_area"]),
		"sha256": digest,
	}


## True for any project resource path inside `addons/aaa_blockout/` that must never ship in an export.
static func should_skip_export_path(path: String) -> bool:
	return path.begins_with(ADDON_PREFIX)


## Strips any unbaked `AaaBlockout` descendant nodes from `scene` during export, preserving non-blockout children.
static func strip_blockouts_from_scene(scene: Node) -> int:
	if scene == null or not is_instance_valid(scene):
		return 0
	var found: Array[Node] = []
	_collect_blockout_nodes_untyped(scene, found)
	var removed := 0
	# Process deepest nodes first so children promoted out of nested blockouts land cleanly under non-blockout parents.
	for i in range(found.size() - 1, -1, -1):
		var node := found[i]
		if not is_instance_valid(node) or node == scene:
			continue
		var parent := node.get_parent()
		if parent != null:
			_reparent_non_blockout_children(node, parent)
			parent.remove_child(node)
		node.free()
		removed += 1
	return removed


## `EditorExportPlugin._customize_scene` helper: returns `null` if `scene` contains no blockouts (avoiding needless
## scene repacking on export), strips child blockouts and returns `scene` when modified, or replaces a root
## `AaaBlockout` with a plain `Node3D` keeping its non-blockout children.
static func customize_scene_for_export(scene: Node) -> Node:
	if scene == null or not is_instance_valid(scene):
		return null
	if scene is AaaBlockout or scene.is_in_group(&"aaa_blockout"):
		# Promote runtime props through every nested blockout before freeing the root.
		strip_blockouts_from_scene(scene)
		var replacement := Node3D.new()
		replacement.name = scene.name
		if scene is Node3D:
			replacement.transform = (scene as Node3D).transform
		var children := scene.get_children()
		for child in children:
			if child is AaaBlockout or child.is_in_group(&"aaa_blockout"):
				continue
			scene.remove_child(child)
			replacement.add_child(child)
			_set_owner_recursive(child, replacement)
		scene.free()
		return replacement
	var removed := strip_blockouts_from_scene(scene)
	return scene if removed > 0 else null


# --- internal helpers -------------------------------------------------------------------------------------------


func _ensure_preview_node() -> void:
	if is_instance_valid(_preview):
		return
	_preview = MeshInstance3D.new()
	_preview.name = "_BlockoutPreview"
	_preview.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	add_child(_preview, false, Node.INTERNAL_MODE_BACK)


func _sync_debug_overlay() -> void:
	var show_wire := debug_view or _selected_face >= 0
	if not show_wire:
		if is_instance_valid(_debug_wire):
			_debug_wire.visible = false
			_debug_wire.mesh = null
		return
	if not is_instance_valid(_debug_wire):
		_debug_wire = MeshInstance3D.new()
		_debug_wire.name = "_BlockoutDebugWire"
		_debug_wire.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_debug_wire.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		add_child(_debug_wire, false, Node.INTERNAL_MODE_BACK)
	_debug_wire.visible = true
	_debug_wire.mesh = get_blockout_mesh().build_debug_wireframe_mesh(_selected_face)
	if _debug_wire.mesh.get_surface_count() > 0:
		_debug_wire.mesh.surface_set_material(0, _get_wire_material())


func _get_grid_material() -> ShaderMaterial:
	if _grid_material == null:
		_grid_material = ShaderMaterial.new()
		_grid_material.shader = GRID_SHADER
	return _grid_material


func _get_wire_material() -> StandardMaterial3D:
	if _wire_material == null:
		_wire_material = StandardMaterial3D.new()
		_wire_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_wire_material.vertex_color_use_as_albedo = true
		_wire_material.no_depth_test = false
	return _wire_material


static func _is_owned_by_scene(node: Node, scene_root: Node) -> bool:
	if node == scene_root or node.owner == null or node.owner == scene_root:
		return true
	return scene_root.is_editable_instance(node.owner)


static func _collect_blockouts(node: Node, scene_root: Node, out: Array[AaaBlockout]) -> void:
	if node is AaaBlockout and _is_owned_by_scene(node, scene_root):
		out.append(node as AaaBlockout)
	var children := node.get_children()
	for child in children:
		_collect_blockouts(child, scene_root, out)


static func _collect_blockout_nodes_untyped(node: Node, out: Array[Node]) -> void:
	if node is AaaBlockout or node.is_in_group(&"aaa_blockout"):
		out.append(node)
	var children := node.get_children()
	for child in children:
		_collect_blockout_nodes_untyped(child, out)


# Removing an active subtree clears owners outside it, including on grandchildren.
static func save_owners(node: Node, owners: Dictionary) -> void:
	owners[node] = node.owner
	for child in node.get_children():
		save_owners(child, owners)


static func restore_owners(owners: Dictionary, removed: Node, replacement: Node) -> void:
	for child: Node in owners:
		var prior: Node = owners[child]
		if prior != null:
			child.owner = replacement if prior == removed else prior


static func _reparent_non_blockout_children(source: Node, new_parent: Node) -> void:
	var src_3d := source as Node3D
	var children := source.get_children()
	for child in children:
		if child is AaaBlockout or child.is_in_group(&"aaa_blockout"):
			continue
		var owners := {}
		save_owners(child, owners)
		var child_3d := child as Node3D
		var combined := src_3d.transform * child_3d.transform if (src_3d != null and child_3d != null) else Transform3D.IDENTITY
		source.remove_child(child)
		new_parent.add_child(child)
		if src_3d != null and child_3d != null:
			child_3d.transform = combined
		var fallback := new_parent.owner if new_parent.owner != null else new_parent
		restore_owners(owners, source, fallback)
		if child.owner == null:
			child.owner = fallback


static func _relative_transform(ancestor: Node, target: Node3D) -> Transform3D:
	var xform := Transform3D.IDENTITY
	var cur: Node = target
	while cur != null and cur != ancestor:
		if cur is Node3D:
			xform = (cur as Node3D).transform * xform
		cur = cur.get_parent()
	return xform


static func _set_owner_recursive(node: Node, new_owner: Node) -> void:
	node.owner = new_owner
	var children := node.get_children()
	for child in children:
		_set_owner_recursive(child, new_owner)
