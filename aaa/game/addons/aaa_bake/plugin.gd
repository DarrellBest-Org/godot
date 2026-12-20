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
## Frames in a row with no scan or import before the editor counts as idle, and the longest wait for that: as long
## as `aaa bake` lets a whole bake run, because a slow machine (llvmpipe) reimports a big scene's textures for minutes.
const IDLE_FRAMES := 30
const IDLE_TIMEOUT_SECONDS := 3600.0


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

	# Opening a scene makes the editor reimport the textures it now sees used in 3D. A bake that ends during
	# that cannot import its own lightmap ("reimport_files() recursively"), and the game would load the old one
	# (seen on a GPU, where MEDIUM takes 13 s; the cloud's 21 min bake always ended after the imports).
	if not await _wait_for_idle_filesystem():
		return _done(false, "the editor was still importing after %d s" % IDLE_TIMEOUT_SECONDS)
	# The editor also reopens its last session's scenes, and the last current one becomes current again after this
	# scene opened: the bake button and "save the scene" would then act on that one.
	if not await _make_current(scene_path):
		return _done(false, "the editor did not keep %s open" % scene_path)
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

	# Once more right before pressing: a late tab switch would hand the editor's bake another scene's node, so
	# select this scene's LightmapGI again too.
	if not await _make_current(scene_path) or not is_instance_valid(lightmap):
		return _done(false, "%s was no longer the edited scene" % scene_path)
	selection.clear()
	selection.add_node(lightmap)
	EditorInterface.edit_node(lightmap)
	for _i in 5:
		await get_tree().process_frame
	if EditorInterface.get_edited_scene_root() != root or not button.is_visible_in_tree():
		return _done(false, "%s was no longer the edited scene with its LightmapGI selected" % scene_path)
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
	if not await _make_current(scene_path):
		return _done(false, "the editor did not keep %s open" % scene_path)
	var error := EditorInterface.save_scene()
	if error != OK:
		return _done(false, "cannot save the scene: %s" % error_string(error))
	# Dependencies read the saved file in either format (.tscn or binary .scn); the time rules out an older save.
	var uses_data := false
	for dependency in ResourceLoader.get_dependencies(scene_path):
		uses_data = uses_data or dependency.split("::").has(data_path)
	if not uses_data or FileAccess.get_modified_time(scene_path) < started_unix:
		return _done(false, "the saved %s does not use %s" % [scene_path, data_path])
	var stale := await _import_lightmaps(data)
	if not stale.is_empty():
		return _done(false, "the new lightmap was not imported: %s" % ", ".join(stale))
	print("BAKE USERS %d textures %d" % [data.get_user_count(), data.lightmap_textures.size()])
	_done(true, "%.1f" % ((Time.get_ticks_msec() - started) / 1000.0))


## True once the editor has had no scan or import for IDLE_FRAMES frames in a row; false after the timeout.
func _wait_for_idle_filesystem() -> bool:
	var filesystem := EditorInterface.get_resource_filesystem()
	var deadline := Time.get_ticks_msec() + int(IDLE_TIMEOUT_SECONDS * 1000.0)
	var quiet := 0
	while quiet < IDLE_FRAMES:
		if Time.get_ticks_msec() > deadline:
			return false
		await get_tree().process_frame
		quiet = 0 if filesystem.is_scanning() or filesystem.is_importing() else quiet + 1
	return true


## Makes scene_path the edited scene again if another one took its place; false if it does not come back.
func _make_current(scene_path: String) -> bool:
	for _i in 600:
		var root := EditorInterface.get_edited_scene_root()
		if root != null and root.scene_file_path == scene_path:
			return true
		EditorInterface.open_scene_from_path(scene_path)  # an open scene: switches to its tab
		await get_tree().process_frame
	return false


## Reimports the bake's lightmap files and returns those whose imported copy is still not of the file on disk
## (none: all good). The editor keeps the source's md5 in `.godot/imported/<file>-<md5 of the path>.md5`.
func _import_lightmaps(data: LightmapGIData) -> PackedStringArray:
	var paths := PackedStringArray()
	var textures: Array = data.lightmap_textures.duplicate()
	var shadowmasks = data.get("shadowmask_textures")  # a shadowmask bake writes these too (Godot 4.4 and later)
	if shadowmasks != null:
		textures.append_array(shadowmasks)
	for texture in textures:
		if texture != null and texture.resource_path.begins_with("res://") and not paths.has(texture.resource_path):
			paths.append(texture.resource_path)
	if paths.is_empty():
		return PackedStringArray(["the lightmap data names no texture files"])
	if not await _wait_for_idle_filesystem():
		return PackedStringArray(["the editor was still importing"])
	EditorInterface.get_resource_filesystem().reimport_files(paths)
	if not await _wait_for_idle_filesystem():
		return PackedStringArray(["the editor was still importing"])
	var stale := PackedStringArray()
	var hidden: bool = ProjectSettings.get_setting("application/config/use_hidden_project_data_directory", true)
	for path in paths:
		var record := ConfigFile.new()
		var imported := "res://%s/imported/%s-%s.md5" % [
				".godot" if hidden else "godot", path.get_file(), path.md5_text()]
		if record.load(imported) != OK or record.get_value("", "source_md5", "") != FileAccess.get_md5(path):
			stale.append(path)
	return stale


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
