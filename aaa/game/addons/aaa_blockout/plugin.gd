@tool
extends EditorPlugin
## Editor plugin for `AaaBlockout` level blockout editing and export stripping.
##
## Provides a 3D viewport toolbar when an `AaaBlockout` node is selected (draw room, push/pull faces, cut doors and
## windows, add stairs and ramps, bake to one static mesh with collision & lightmap UVs, and toggle debug wireframe),
## direct 3D viewport face picking with `EditorUndoRedoManager` byte-identical snapshots, and an `EditorExportPlugin`
## that strips `addons/aaa_blockout/*` and unbaked `AaaBlockout` nodes so nothing of the tool ships in an export.
## Costs nothing when unused: no `_process`, no autoload, no per-frame allocation.

const BlockoutNode := preload("res://addons/aaa_blockout/blockout_node.gd")

enum ToolMode {
	PUSH_PULL,
	DOOR,
	WINDOW,
	STAIRS,
	RAMP,
}


class _BlockoutExportPlugin extends EditorExportPlugin:
	func _get_name() -> String:
		return "AaaBlockoutExportStrip"

	func _export_file(path: String, _type: String, _features: PackedStringArray) -> void:
		if BlockoutNode.should_skip_export_path(path):
			skip()

	func _begin_customize_scenes(_platform: EditorExportPlatform, _features: PackedStringArray) -> bool:
		return true

	func _get_customization_configuration_hash() -> int:
		return 1

	func _customize_scene(scene: Node, _path: String) -> Node:
		return BlockoutNode.customize_scene_for_export(scene)


var _export_plugin: _BlockoutExportPlugin = null
var _toolbar: HBoxContainer = null
var _mode_select: OptionButton = null
var _facing_select: OptionButton = null
var _step_spin: SpinBox = null
var _width_spin: SpinBox = null
var _height_spin: SpinBox = null
var _depth_spin: SpinBox = null
var _debug_button: Button = null
var _selected: AaaBlockout = null
var _mode: int = ToolMode.PUSH_PULL
var _facing_mode := 0  # 0: Camera cardinal, 1: +Z, 2: -Z, 3: +X, 4: -X


func _enter_tree() -> void:
	set_process(false)
	set_physics_process(false)
	_export_plugin = _BlockoutExportPlugin.new()
	add_export_plugin(_export_plugin)
	_build_toolbar()
	add_control_to_container(EditorPlugin.CONTAINER_SPATIAL_EDITOR_MENU, _toolbar)
	_toolbar.visible = false


func _exit_tree() -> void:
	_selected = null
	if _export_plugin != null:
		remove_export_plugin(_export_plugin)
		_export_plugin = null
	if is_instance_valid(_toolbar):
		remove_control_from_container(EditorPlugin.CONTAINER_SPATIAL_EDITOR_MENU, _toolbar)
		_toolbar.queue_free()
		_toolbar = null


func _handles(object: Object) -> bool:
	return object is AaaBlockout


func _edit(object: Object) -> void:
	if is_instance_valid(_selected):
		_selected.set_selected_face(-1)
	_selected = object as AaaBlockout if object is AaaBlockout else null
	if is_instance_valid(_selected) and is_instance_valid(_debug_button):
		_debug_button.button_pressed = _selected.debug_view


func _make_visible(visible: bool) -> void:
	if is_instance_valid(_toolbar):
		_toolbar.visible = visible and is_instance_valid(_selected)
	if not visible and is_instance_valid(_selected):
		_selected.set_selected_face(-1)


func _forward_3d_gui_input(viewport_camera: Camera3D, event: InputEvent) -> int:
	if not is_instance_valid(_selected) or not _selected.is_inside_tree():
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	if not (event is InputEventMouseButton):
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	var mb := event as InputEventMouseButton
	if not mb.pressed or mb.button_index != MOUSE_BUTTON_LEFT:
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	var ray_origin := viewport_camera.project_ray_origin(mb.position)
	var ray_dir := viewport_camera.project_ray_normal(mb.position)
	var inv := _selected.global_transform.affine_inverse()
	var local_origin := inv * ray_origin
	var local_dir := (inv.basis * ray_dir).normalized()
	var mesh := _selected.get_blockout_mesh()
	var face_idx := mesh.pick_face(local_origin, local_dir)
	if face_idx < 0:
		_selected.set_selected_face(-1)
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	var faces := mesh.get_exposed_faces()
	var hit_face: Dictionary = faces[face_idx]
	var face_n: Vector3 = hit_face["normal"]
	var denom := face_n.dot(local_dir)
	if absf(denom) < 1e-6:
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	var hit_t := (float(hit_face["d"]) - face_n.dot(local_origin)) / denom
	var raw_hit := local_origin + local_dir * hit_t
	var hit_pt := mesh.snap_vec(raw_hit)
	_selected.set_selected_face(face_idx)

	if _mode == ToolMode.PUSH_PULL:
		if mb.shift_pressed:
			var dist := float(_step_spin.value) * (-1.0 if mb.alt_pressed else 1.0)
			_push_pull_and_track(face_idx, dist, "Blockout Push/Pull")
		return EditorPlugin.AFTER_GUI_INPUT_STOP
	if _mode == ToolMode.DOOR:
		var door_n := Vector3(face_n.x, 0.0, face_n.z)
		if door_n.length_squared() < 1e-4:
			return EditorPlugin.AFTER_GUI_INPUT_STOP
		var w := float(_width_spin.value)
		var h := float(_height_spin.value)
		var d := float(_depth_spin.value)
		var verts_f: PackedVector3Array = hit_face["verts"]
		var floor_y := _face_min_y(verts_f)
		var n2 := door_n.normalized()
		var door_center := compute_wall_opening_center(raw_hit, floor_y, n2, d, _selected.grid_snap)
		_run_mesh_edit("Blockout Cut Door", func(m: AaaBlockoutMesh) -> bool:
			return m.cut_door(door_center, w, h, d, n2))
		return EditorPlugin.AFTER_GUI_INPUT_STOP
	if _mode == ToolMode.WINDOW:
		var win_n := Vector3(face_n.x, 0.0, face_n.z)
		if win_n.length_squared() < 1e-4:
			return EditorPlugin.AFTER_GUI_INPUT_STOP
		var w := float(_width_spin.value)
		var d := float(_depth_spin.value)
		var verts_f: PackedVector3Array = hit_face["verts"]
		var floor_y := _face_min_y(verts_f)
		var wall_h := maxf(0.4, _face_max_y(verts_f) - floor_y)
		var sill := minf(0.9, wall_h * 0.3)
		var h := minf(float(_height_spin.value), maxf(0.2, wall_h - sill - 0.15))
		var n2 := win_n.normalized()
		var win_center := compute_wall_opening_center(raw_hit, floor_y, n2, d, _selected.grid_snap)
		_run_mesh_edit("Blockout Cut Window", func(m: AaaBlockoutMesh) -> bool:
			return m.cut_window(win_center, w, h, sill, d, n2))
		return EditorPlugin.AFTER_GUI_INPUT_STOP
	if _mode == ToolMode.STAIRS:
		var w := float(_width_spin.value)
		var h := float(_height_spin.value)
		var run := float(_depth_spin.value)
		var steps := maxi(2, roundi(h / 0.2))
		var dir := _resolve_facing_dir(viewport_camera, inv.basis)
		_run_mesh_edit("Blockout Add Stairs", func(m: AaaBlockoutMesh) -> bool:
			return m.add_stairs(hit_pt, w, h, run, steps, dir))
		return EditorPlugin.AFTER_GUI_INPUT_STOP
	if _mode == ToolMode.RAMP:
		var w := float(_width_spin.value)
		var h := float(_height_spin.value)
		var run := float(_depth_spin.value)
		var dir := _resolve_facing_dir(viewport_camera, inv.basis)
		_run_mesh_edit("Blockout Add Ramp", func(m: AaaBlockoutMesh) -> bool:
			return m.add_ramp(hit_pt, w, h, run, dir))
		return EditorPlugin.AFTER_GUI_INPUT_STOP
	return EditorPlugin.AFTER_GUI_INPUT_PASS


func _build_toolbar() -> void:
	_toolbar = HBoxContainer.new()
	_toolbar.name = "AaaBlockoutToolbar"

	_mode_select = OptionButton.new()
	_mode_select.add_item("Push/Pull", ToolMode.PUSH_PULL)
	_mode_select.add_item("Door", ToolMode.DOOR)
	_mode_select.add_item("Window", ToolMode.WINDOW)
	_mode_select.add_item("Stairs", ToolMode.STAIRS)
	_mode_select.add_item("Ramp", ToolMode.RAMP)
	_mode_select.item_selected.connect(_on_mode_selected)
	_toolbar.add_child(_mode_select)

	_facing_select = OptionButton.new()
	_facing_select.add_item("Dir:Cam", 0)
	_facing_select.add_item("Dir:+Z", 1)
	_facing_select.add_item("Dir:-Z", 2)
	_facing_select.add_item("Dir:+X", 3)
	_facing_select.add_item("Dir:-X", 4)
	_facing_select.item_selected.connect(_on_facing_selected)
	_toolbar.add_child(_facing_select)

	_width_spin = _make_spin("W", 1.2, 0.1, 64.0, 0.1)
	_height_spin = _make_spin("H", 2.2, 0.1, 32.0, 0.1)
	_depth_spin = _make_spin("D", 1.0, 0.1, 64.0, 0.1)
	_step_spin = _make_spin("Step", 0.25, 0.05, 16.0, 0.05)

	_add_button("Room", _on_add_room)
	_add_button("Push +", _on_push_pressed)
	_add_button("Pull -", _on_pull_pressed)
	_add_button("Stairs", _on_add_stairs)
	_add_button("Ramp", _on_add_ramp)
	_add_button("Bake", _on_bake_pressed)

	_debug_button = Button.new()
	_debug_button.text = "Wire"
	_debug_button.toggle_mode = true
	_debug_button.toggled.connect(_on_debug_toggled)
	_toolbar.add_child(_debug_button)


func _make_spin(prefix: String, initial: float, lo: float, hi: float, step: float) -> SpinBox:
	var spin := SpinBox.new()
	spin.prefix = prefix + ":"
	spin.min_value = lo
	spin.max_value = hi
	spin.step = step
	spin.value = initial
	spin.custom_minimum_size = Vector2(78.0, 0.0)
	_toolbar.add_child(spin)
	return spin


func _add_button(label: String, handler: Callable) -> void:
	var btn := Button.new()
	btn.text = label
	btn.pressed.connect(handler)
	_toolbar.add_child(btn)


func _on_mode_selected(index: int) -> void:
	_mode = _mode_select.get_item_id(index)


func _on_facing_selected(index: int) -> void:
	_facing_mode = _facing_select.get_item_id(index)


func _on_add_room() -> void:
	if not is_instance_valid(_selected):
		return
	var w := maxf(float(_width_spin.value), 2.0)
	var h := maxf(float(_height_spin.value), 2.5)
	var d := maxf(float(_depth_spin.value), 2.0)
	_run_mesh_edit("Blockout Add Room", func(m: AaaBlockoutMesh) -> bool:
		return m.add_room(Vector3.ZERO, Vector3(w, h, d)))


func _on_push_pressed() -> void:
	if not is_instance_valid(_selected):
		return
	var face_idx := _selected.get_selected_face()
	if face_idx < 0:
		return
	_push_pull_and_track(face_idx, float(_step_spin.value), "Blockout Push Face")


func _on_pull_pressed() -> void:
	if not is_instance_valid(_selected):
		return
	var face_idx := _selected.get_selected_face()
	if face_idx < 0:
		return
	_push_pull_and_track(face_idx, -float(_step_spin.value), "Blockout Pull Face")


func _on_add_stairs() -> void:
	if not is_instance_valid(_selected):
		return
	var w := float(_width_spin.value)
	var h := float(_height_spin.value)
	var run := maxf(float(_depth_spin.value), 1.5)
	var steps := maxi(2, roundi(h / 0.2))
	var dir := _resolve_facing_dir(null, Basis.IDENTITY)
	_run_mesh_edit("Blockout Add Stairs", func(m: AaaBlockoutMesh) -> bool:
		return m.add_stairs(Vector3.ZERO, w, h, run, steps, dir))


func _on_add_ramp() -> void:
	if not is_instance_valid(_selected):
		return
	var w := float(_width_spin.value)
	var h := float(_height_spin.value)
	var run := maxf(float(_depth_spin.value), 1.5)
	var dir := _resolve_facing_dir(null, Basis.IDENTITY)
	_run_mesh_edit("Blockout Add Ramp", func(m: AaaBlockoutMesh) -> bool:
		return m.add_ramp(Vector3.ZERO, w, h, run, dir))


func _on_bake_pressed() -> void:
	if not is_instance_valid(_selected):
		return
	var root := EditorInterface.get_edited_scene_root()
	if root == null or _selected == root:
		return
	var parent := _selected.get_parent()
	if parent == null or _selected.get_blockout_mesh().cell_count() == 0:
		return
	var old_node := _selected
	var baked_node := BlockoutNode.build_baked_mesh_instance(
			old_node.get_blockout_mesh(), String(old_node.name), old_node.lightmap_texel_size)
	baked_node.transform = old_node.transform
	var ur := get_undo_redo()
	ur.create_action("Blockout Bake")
	ur.add_do_method(self, &"_swap_node_for_bake", parent, old_node, baked_node, root)
	ur.add_undo_method(self, &"_swap_node_for_bake", parent, baked_node, old_node, root)
	ur.add_do_reference(baked_node)
	ur.add_undo_reference(old_node)
	ur.commit_action(true)


func _swap_node_for_bake(parent: Node, remove_node: Node, add_node: Node, scene_root: Node) -> void:
	if not is_instance_valid(parent) or not is_instance_valid(remove_node) or not is_instance_valid(add_node):
		return
	swap_bake_nodes(parent, remove_node, add_node, scene_root)
	var sel := EditorInterface.get_selection()
	sel.clear()
	sel.add_node(add_node)


static func swap_bake_nodes(parent: Node, remove_node: Node, add_node: Node, scene_root: Node) -> void:
	var idx := remove_node.get_index() if remove_node.get_parent() == parent else -1
	# Preserve non-blockout, non-baked-collision children across bake and undo.
	var moved_children: Array[Node] = []
	for child in remove_node.get_children():
		if child.name == &"Collision" and remove_node.has_meta(&"aaa_blockout_baked"):
			continue
		moved_children.append(child)
	var owners := {}
	for child in moved_children:
		BlockoutNode.save_owners(child, owners)
	if remove_node.get_parent() == parent:
		parent.remove_child(remove_node)
	if add_node.get_parent() == null:
		parent.add_child(add_node)
		if idx >= 0 and idx < parent.get_child_count():
			parent.move_child(add_node, idx)
	add_node.owner = scene_root
	for child in moved_children:
		remove_node.remove_child(child)
		add_node.add_child(child)
	BlockoutNode.restore_owners(owners, remove_node, add_node)
	if add_node.has_meta(&"aaa_blockout_baked"):
		var col := add_node.get_node_or_null(^"Collision")
		if col != null:
			col.owner = scene_root
			var shp := col.get_node_or_null(^"Shape")
			if shp != null:
				shp.owner = scene_root


func _push_pull_and_track(face_idx: int, dist: float, action_name: String) -> void:
	if not is_instance_valid(_selected):
		return
	var mesh := _selected.get_blockout_mesh()
	var faces := mesh.get_exposed_faces()
	if face_idx < 0 or face_idx >= faces.size():
		return
	var cell_ref := mesh.get_face_cell_ref(face_idx)
	var face_n: Vector3 = faces[face_idx]["normal"]
	var expected_cen: Vector3 = (faces[face_idx]["centroid"] as Vector3) + face_n * dist
	if _run_mesh_edit(action_name, func(m: AaaBlockoutMesh) -> bool:
			return m.push_pull_face(face_idx, dist)):
		var next_idx := _selected.get_blockout_mesh().find_exposed_face_for_cell(
				cell_ref.x, cell_ref.y, face_n, expected_cen)
		_selected.set_selected_face(next_idx)


func _resolve_facing_dir(viewport_camera: Camera3D, local_inv_basis: Basis) -> Vector3:
	match _facing_mode:
		1: return Vector3.BACK
		2: return Vector3.FORWARD
		3: return Vector3.RIGHT
		4: return Vector3.LEFT
		_:
			if viewport_camera != null:
				var world_fwd := -viewport_camera.global_transform.basis.z
				return cardinal_direction(local_inv_basis * world_fwd)
			return Vector3.BACK


## Snaps `hit_pt` tangentially along the wall (never along `wall_normal`) and offsets inward by `depth * 0.5`
## so a door or window of thickness `depth` cuts cleanly through a wall starting at `hit_pt`.
static func compute_wall_opening_center(hit_pt: Vector3, floor_y: float, wall_normal: Vector3,
		depth: float, grid_snap: float) -> Vector3:
	var n := Vector3(wall_normal.x, 0.0, wall_normal.z)
	if n.length_squared() < 1e-8:
		return Vector3(hit_pt.x, floor_y, hit_pt.z)
	n = n.normalized()
	var t := Vector3.UP.cross(n).normalized()
	var along_t := hit_pt.dot(t)
	if grid_snap > 0.0 and is_finite(grid_snap):
		along_t = snappedf(along_t, grid_snap)
	var along_n := hit_pt.dot(n) - depth * 0.5
	var snapped_xz := t * along_t + n * along_n
	return Vector3(snapped_xz.x, floor_y, snapped_xz.z)


## Snaps a horizontal direction to the nearest cardinal axis (+X, -X, +Z, -Z); defaults to +Z when vertical/zero.
static func cardinal_direction(dir: Vector3) -> Vector3:
	var flat := Vector3(dir.x, 0.0, dir.z)
	if flat.length_squared() < 1e-8:
		return Vector3.BACK
	if absf(flat.x) >= absf(flat.z):
		return Vector3.RIGHT if flat.x >= 0.0 else Vector3.LEFT
	return Vector3.BACK if flat.z >= 0.0 else Vector3.FORWARD


static func _face_min_y(verts: PackedVector3Array) -> float:
	if verts.is_empty():
		return 0.0
	var lo := verts[0].y
	for i in range(1, verts.size()):
		lo = minf(lo, verts[i].y)
	return lo


static func _face_max_y(verts: PackedVector3Array) -> float:
	if verts.is_empty():
		return 0.0
	var hi := verts[0].y
	for i in range(1, verts.size()):
		hi = maxf(hi, verts[i].y)
	return hi


func _on_debug_toggled(pressed: bool) -> void:
	if is_instance_valid(_selected):
		_selected.debug_view = pressed


func _run_mesh_edit(action_name: String, op: Callable) -> bool:
	if not is_instance_valid(_selected):
		return false
	var mesh := _selected.get_blockout_mesh()
	var before := mesh.serialize_bytes()
	var ok := bool(op.call(mesh))
	if not ok:
		return false
	var after := mesh.serialize_bytes()
	var ur := get_undo_redo()
	ur.create_action(action_name)
	ur.add_do_method(_selected, &"apply_bytes", after)
	ur.add_undo_method(_selected, &"apply_bytes", before)
	ur.commit_action(true)
	return true
