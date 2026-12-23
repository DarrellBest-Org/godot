@tool
extends EditorPlugin
## Editor plugin for `addons/aaa_spline`: watches edited `Path3D` curves and rebuilds dependent
## `AaaSplineMesh` and `AaaSplineScatter` spans as control points move, with zero per-frame polling.
##
## Adds "Rebuild Spline" and "Snap to Ground" actions to the 3D viewport toolbar whenever a `Path3D`,
## `AaaSplineMesh`, `AaaSplineScatter` or `AaaGroundFollow` node is selected.

const SplineMesh := preload("res://addons/aaa_spline/spline_mesh.gd")
const SplineScatter := preload("res://addons/aaa_spline/spline_scatter.gd")
const GroundFollow := preload("res://addons/aaa_spline/ground_follow.gd")

var _toolbar: HBoxContainer
var _watched_callbacks: Dictionary = {}  # Curve3D -> Callable
var _pending_curves: Array[Curve3D] = []
var _flush_queued := false


func _enter_tree() -> void:
	set_process(false)
	set_physics_process(false)
	_toolbar = HBoxContainer.new()
	_toolbar.visible = false
	var rebuild_btn := Button.new()
	rebuild_btn.text = "Rebuild Spline"
	rebuild_btn.flat = true
	rebuild_btn.pressed.connect(_on_rebuild_pressed)
	var snap_btn := Button.new()
	snap_btn.text = "Snap to Ground"
	snap_btn.flat = true
	snap_btn.pressed.connect(_on_snap_pressed)
	_toolbar.add_child(rebuild_btn)
	_toolbar.add_child(snap_btn)
	add_control_to_container(EditorPlugin.CONTAINER_SPATIAL_EDITOR_MENU, _toolbar)
	var sel := EditorInterface.get_selection()
	if sel != null and not sel.selection_changed.is_connected(_on_selection_changed):
		sel.selection_changed.connect(_on_selection_changed)
	if not scene_changed.is_connected(_on_scene_changed):
		scene_changed.connect(_on_scene_changed)
	_on_selection_changed()


func _exit_tree() -> void:
	_flush_queued = false
	_pending_curves.clear()
	_clear_watched_curves()
	var sel := EditorInterface.get_selection()
	if sel != null and sel.selection_changed.is_connected(_on_selection_changed):
		sel.selection_changed.disconnect(_on_selection_changed)
	if scene_changed.is_connected(_on_scene_changed):
		scene_changed.disconnect(_on_scene_changed)
	if _toolbar != null and is_instance_valid(_toolbar):
		remove_control_from_container(EditorPlugin.CONTAINER_SPATIAL_EDITOR_MENU, _toolbar)
		_toolbar.free()
	_toolbar = null


func _handles(object: Object) -> bool:
	return object is Path3D or object is SplineMesh or object is SplineScatter or object is GroundFollow


func _on_scene_changed(_scene_root: Node) -> void:
	_pending_curves.clear()
	_on_selection_changed()


func _on_selection_changed() -> void:
	_clear_watched_curves()
	var sel := EditorInterface.get_selection()
	if sel == null:
		if _toolbar != null:
			_toolbar.visible = false
		return
	var selected := sel.get_selected_nodes()
	var show_bar := false
	for node in selected:
		if not is_instance_valid(node):
			continue
		if node is Path3D:
			show_bar = true
			_watch_curve((node as Path3D).curve)
		elif node is SplineMesh:
			show_bar = true
			_watch_curve((node as SplineMesh).effective_curve())
		elif node is SplineScatter:
			show_bar = true
			_watch_curve((node as SplineScatter).effective_curve())
		elif node is GroundFollow:
			show_bar = true
	if _toolbar != null:
		_toolbar.visible = show_bar


func _watch_curve(c: Curve3D) -> void:
	if c == null or not is_instance_valid(c) or _watched_callbacks.has(c):
		return
	var cb := _on_curve_changed.bind(c)
	_watched_callbacks[c] = cb
	if not c.changed.is_connected(cb):
		c.changed.connect(cb)


func _clear_watched_curves() -> void:
	var snap := _watched_callbacks.duplicate()
	_watched_callbacks.clear()
	for c: Variant in snap:
		if c != null and is_instance_valid(c) and c is Curve3D:
			var cb: Callable = snap[c]
			if (c as Curve3D).changed.is_connected(cb):
				(c as Curve3D).changed.disconnect(cb)


func _on_curve_changed(c: Curve3D) -> void:
	if c == null or not is_instance_valid(c):
		return
	if not _pending_curves.has(c):
		_pending_curves.append(c)
	if not _flush_queued:
		_flush_queued = true
		_flush_pending.call_deferred()


func _flush_pending() -> void:
	_flush_queued = false
	var batch := _pending_curves.duplicate()
	_pending_curves.clear()
	var root := EditorInterface.get_edited_scene_root()
	if root == null or not is_instance_valid(root):
		return
	for c in batch:
		if c != null and is_instance_valid(c):
			notify_curve_edited(root, c)


func _on_rebuild_pressed() -> void:
	var root := EditorInterface.get_edited_scene_root()
	var sel := EditorInterface.get_selection()
	if root == null or sel == null:
		return
	for node in sel.get_selected_nodes().duplicate():
		if not is_instance_valid(node):
			continue
		if node is Path3D and (node as Path3D).curve != null:
			notify_curve_edited(root, (node as Path3D).curve, true)
		elif node is SplineMesh:
			(node as SplineMesh).rebuild(true)
		elif node is SplineScatter:
			(node as SplineScatter).rebuild(true)


func _on_snap_pressed() -> void:
	var sel := EditorInterface.get_selection()
	if sel == null:
		return
	for node in sel.get_selected_nodes().duplicate():
		if not is_instance_valid(node):
			continue
		if node is GroundFollow:
			(node as GroundFollow).snap_target()
		elif node is Path3D:
			var gf := GroundFollow.new()
			var p := node as Path3D
			var world := p.get_world_3d()
			if world != null and world.direct_space_state != null and p.curve != null:
				gf.snap_to_physics(p.curve, world.direct_space_state, p.global_transform, gf._collect_excludes(p))
			gf.free()


## Rebuilds dependent `AaaSplineMesh` and `AaaSplineScatter` nodes under `scene_root` for `edited_curve`.
## When `force_all` is false, respects `auto_rebuild = false` and skips nodes already directly bound to
## `edited_curve.changed` so a single drag never triggers a duplicate rebuild or stalls the main thread.
static func notify_curve_edited(scene_root: Node, edited_curve: Curve3D, force_all: bool = false) -> int:
	if scene_root == null or not is_instance_valid(scene_root) or edited_curve == null:
		return 0
	var stack: Array[Node] = [scene_root]
	var targets: Array[Node] = []
	while not stack.is_empty():
		var cur: Node = stack.pop_back()
		if cur == null or not is_instance_valid(cur):
			continue
		if cur is SplineMesh and (cur as SplineMesh).effective_curve() == edited_curve:
			targets.append(cur)
		elif cur is SplineScatter and (cur as SplineScatter).effective_curve() == edited_curve:
			targets.append(cur)
		for child in cur.get_children():
			stack.append(child)
	var triggered := 0
	for t in targets:
		if not is_instance_valid(t):
			continue
		if t is SplineMesh:
			var sm := t as SplineMesh
			if not force_all and (not sm.auto_rebuild or sm.is_bound_to_curve(edited_curve)):
				continue
			if sm.use_threads and not force_all:
				sm.rebuild_async(false)
			else:
				sm.rebuild(force_all)
			triggered += 1
		elif t is SplineScatter:
			var sc := t as SplineScatter
			if not force_all and (not sc.auto_rebuild or sc.is_bound_to_curve(edited_curve)):
				continue
			if sc.use_threads and not force_all:
				sc.rebuild_async(false)
			else:
				sc.rebuild(force_all)
			triggered += 1
	return triggered
