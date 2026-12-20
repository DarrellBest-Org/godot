@tool
extends EditorPlugin
## Command-line lightmap baking for stock Godot.
##
## `LightmapGI.bake()` is not exposed to scripts (its binding is commented out in scene/3d/lightmap_gi.cpp),
## so the only way to bake without a person is to do what a person does: open the scene in the editor,
## select the LightmapGI and press "Bake Lightmaps". This plugin does exactly that when the editor is
## started with `-- --aaa-bake=res://path/to/scene.tscn`, then saves the scene and quits:
##
##     godot --editor --path game -- --aaa-bake=res://slices/pool/pool.tscn
##
## It needs a real RenderingDevice (the lightmapper is GPU compute), so not `--headless`; xvfb with a
## software Vulkan driver works. It prints `BAKE OK <seconds>` or `BAKE FAIL <reason>` and exits 0 or 1.
## Without the argument the plugin does nothing.
##
## `--aaa-bake-quality=low|medium|high|ultra` and `--aaa-bake-texel-scale=F` override the node's settings for
## this bake only (a quick preview bake on a slow machine); the saved scene keeps its own values.

const ARGUMENT := "--aaa-bake="
const QUALITY_ARGUMENT := "--aaa-bake-quality="
const TEXEL_ARGUMENT := "--aaa-bake-texel-scale="
const QUALITIES := {"low": LightmapGI.BAKE_QUALITY_LOW, "medium": LightmapGI.BAKE_QUALITY_MEDIUM,
		"high": LightmapGI.BAKE_QUALITY_HIGH, "ultra": LightmapGI.BAKE_QUALITY_ULTRA}
const BUTTON_TEXT := "Bake Lightmaps"


func _enter_tree() -> void:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(ARGUMENT):
			_bake.call_deferred(argument.trim_prefix(ARGUMENT))
			return


func _bake(scene_path: String) -> void:
	var filesystem := EditorInterface.get_resource_filesystem()
	while filesystem.is_scanning():
		await get_tree().process_frame
	if not ResourceLoader.exists(scene_path):
		return _done(false, "no scene at %s" % scene_path)
	# The editor reopens the last session's scenes a while after it starts and makes the last current one
	# active. If that lands after we open ours, the bake button bakes the other scene and overwrites ITS
	# lightmap (it baked pool.tscn when asked for pool_clay.tscn). Wait until the open scenes stop changing.
	var open_scenes := EditorInterface.get_open_scenes()
	var steady := 0
	for _i in 1200:
		await get_tree().process_frame
		var now := EditorInterface.get_open_scenes()
		steady = steady + 1 if now == open_scenes else 0
		open_scenes = now
		if steady >= 60:
			break
	EditorInterface.open_scene_from_path(scene_path)
	# A big scene, or one whose tool scripts work in _ready, can take a while to become the edited scene.
	var root: Node = null
	for _i in 600:
		await get_tree().process_frame
		root = EditorInterface.get_edited_scene_root()
		if root != null and root.scene_file_path == scene_path:
			break
	if root == null or root.scene_file_path != scene_path:
		return _done(false, "the editor did not open %s" % scene_path)
	var found := root.find_children("*", "LightmapGI", true, false)
	if found.is_empty():
		return _done(false, "%s has no LightmapGI node" % scene_path)
	var lightmap: LightmapGI = found[0]

	# The editor asks for a save path in a dialog unless the node already points at a .lmbake file.
	var data_path := scene_path.get_basename() + ".lmbake"
	if lightmap.light_data == null or lightmap.light_data.resource_path != data_path:
		var error := ResourceSaver.save(LightmapGIData.new(), data_path)
		if error != OK:
			return _done(false, "cannot create %s: %s" % [data_path, error_string(error)])
		lightmap.light_data = ResourceLoader.load(data_path, "", ResourceLoader.CACHE_MODE_REPLACE)

	var selection := EditorInterface.get_selection()
	selection.clear()
	selection.add_node(lightmap)
	EditorInterface.edit_node(lightmap)
	for _i in 5:
		await get_tree().process_frame
	var button := _find_button(EditorInterface.get_base_control())
	if button == null:
		return _done(false, "no '%s' button: the editor layout changed, update aaa_bake" % BUTTON_TEXT)
	if button.disabled:
		return _done(false, "baking is disabled: this renderer has no RenderingDevice")

	var saved_quality := lightmap.quality
	var saved_texel_scale := lightmap.texel_scale
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(QUALITY_ARGUMENT):
			var name := argument.trim_prefix(QUALITY_ARGUMENT)
			if not QUALITIES.has(name):
				return _done(false, "unknown bake quality '%s' (low, medium, high, ultra)" % name)
			lightmap.quality = QUALITIES[name]
		elif argument.begins_with(TEXEL_ARGUMENT):
			var scale := argument.trim_prefix(TEXEL_ARGUMENT).to_float()
			if scale <= 0.0:
				return _done(false, "bad texel scale: %s" % argument)
			lightmap.texel_scale = scale
	print("BAKE START quality=%d texel_scale=%.3f" % [lightmap.quality, lightmap.texel_scale])

	# Last check before the bake starts: the scene and node we prepared are still the ones being edited.
	if EditorInterface.get_edited_scene_root() != root or not lightmap.is_inside_tree():
		return _done(false, "the editor switched away from %s before the bake; nothing was baked" % scene_path)
	var started_unix := int(Time.get_unix_time_from_system())
	var started := Time.get_ticks_msec()
	button.pressed.emit()  # blocks until the bake ends
	await get_tree().process_frame
	lightmap.quality = saved_quality
	lightmap.texel_scale = saved_texel_scale
	# A failed bake leaves an older lightmap in place: only data written since the bake started counts, and
	# an error dialog fails it whatever the files say.
	var data := lightmap.light_data
	var dialog := _dialog_text()
	if not dialog.is_empty():
		return _done(false, "the editor reported: %s" % dialog)
	if data == null or data.get_user_count() == 0 or FileAccess.get_modified_time(data_path) < started_unix:
		return _done(false, "the bake wrote no new lightmap")
	var error := EditorInterface.save_scene()
	if error != OK:
		return _done(false, "cannot save the scene: %s" % error_string(error))
	print("BAKE USERS %d textures %d" % [data.get_user_count(), data.lightmap_textures.size()])
	_done(true, "%.1f" % ((Time.get_ticks_msec() - started) / 1000.0))


func _find_button(node: Node) -> Button:
	var button := node as Button
	if button != null and button.text == BUTTON_TEXT:
		return button
	for child in node.get_children(true):
		var hit := _find_button(child)
		if hit != null:
			return hit
	return null


## The editor reports a failed bake in a dialog, not on the console: this reads the open dialog's text.
func _dialog_text() -> String:
	for node in EditorInterface.get_base_control().find_children("*", "AcceptDialog", true, false):
		var dialog := node as AcceptDialog
		var text := dialog.dialog_text.to_lower()
		if dialog.visible and ("bake" in text or "lightmap" in text or "fail" in text or "error" in text):
			return dialog.dialog_text.replace("\n", " ")
	return ""


func _done(ok: bool, detail: String) -> void:
	print("BAKE %s %s" % ["OK" if ok else "FAIL", detail])
	get_tree().quit(0 if ok else 1)
