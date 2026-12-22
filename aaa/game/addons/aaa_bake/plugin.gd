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
## Without the argument the plugin does nothing. Every LightmapGI of the scene is baked, one after the other, each to
## its own .lmbake file; those inside instanced scenes are named and left to a bake of their own scene.
##
## `--aaa-bake-quality=low|medium|high|ultra` and `--aaa-bake-texel-scale=F` override the node's settings for
## this bake only (a quick preview bake on a slow machine); the saved scene keeps its own values.
##
## On engines whose lightmapper reads the sky half a turn off (see _lightmapper_turns_sky) the scene's sky is
## turned the other half for the bake only, and printed as `BAKE SKY ...`; the saved scene keeps its own rotation.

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
	# Nobody watches this editor, but it would draw its 3D view of the whole scene on every frame waited for below and
	# at every progress step of the bake: minutes a time on a software renderer. The bake draws what it needs itself.
	RenderingServer.render_loop_enabled = false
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
	var lightmaps: Array[LightmapGI] = []
	for node: LightmapGI in root.find_children("*", "LightmapGI", true, false):
		# This scene file keeps no changes to the insides of an instanced scene, so a bake of that node would be lost.
		if node == root or node.owner == root or root.is_editable_instance(node.owner):
			lightmaps.append(node)
		else:
			print("BAKE WARNING %s belongs to %s and is not baked here; bake that scene" % [
					root.get_path_to(node), node.owner.scene_file_path])
	if lightmaps.is_empty():
		return _done(false, "%s has no LightmapGI node of its own" % scene_path)
	var data_paths := _data_paths(scene_path, root, lightmaps)
	var started := Time.get_ticks_msec()
	for i in lightmaps.size():
		print("BAKE LIGHTMAP %d of %d: %s to %s" % [i + 1, lightmaps.size(), root.get_path_to(lightmaps[i]), data_paths[i]])
		var problem := await _bake_lightmap(scene_path, root, lightmaps[i], data_paths[i])
		if not problem.is_empty():
			return _done(false, "%s: %s" % [root.get_path_to(lightmaps[i]), problem])
	_done(true, "%.1f" % ((Time.get_ticks_msec() - started) / 1000.0))


## Where each LightmapGI's data goes. The one that already uses `<scene>.lmbake` keeps it, and a scene's only one gets
## it; the others are named after their place in the scene, so adding one never moves another's file.
func _data_paths(scene_path: String, root: Node, lightmaps: Array[LightmapGI]) -> PackedStringArray:
	var own := scene_path.get_basename() + ".lmbake"
	var paths := PackedStringArray()
	for lightmap in lightmaps:
		var uses_own := lightmap.light_data != null and lightmap.light_data.resource_path == own
		if not paths.has(own) and (uses_own or lightmaps.size() == 1):
			paths.append(own)
			continue
		var place := String(root.get_path_to(lightmap)).validate_filename().to_lower()
		var path := "%s.%s.lmbake" % [scene_path.get_basename(), place]
		var number := 2
		while paths.has(path):
			path = "%s.%s_%d.lmbake" % [scene_path.get_basename(), place, number]
			number += 1
		paths.append(path)
	return paths


## Bakes one LightmapGI to `data_path` and saves the scene. Returns what went wrong, or "".
func _bake_lightmap(scene_path: String, root: Node, lightmap: LightmapGI, data_path: String) -> String:
	# The editor asks for a save path in a dialog unless the node already points at a .lmbake file.
	if lightmap.light_data == null or lightmap.light_data.resource_path != data_path:
		var error := ResourceSaver.save(LightmapGIData.new(), data_path)
		if error != OK:
			return "cannot create %s: %s" % [data_path, error_string(error)]
		lightmap.light_data = ResourceLoader.load(data_path, "", ResourceLoader.CACHE_MODE_REPLACE)

	var selection := EditorInterface.get_selection()
	selection.clear()
	selection.add_node(lightmap)
	EditorInterface.edit_node(lightmap)
	for _i in 5:
		await get_tree().process_frame
	var button := _find_button(EditorInterface.get_base_control())
	if button == null:
		return "no '%s' button: the editor layout changed, update aaa_bake" % BUTTON_TEXT
	if button.disabled:
		return "baking is disabled: this renderer has no RenderingDevice"

	var saved_quality := lightmap.quality
	var saved_texel_scale := lightmap.texel_scale
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(QUALITY_ARGUMENT):
			var name := argument.trim_prefix(QUALITY_ARGUMENT)
			if not QUALITIES.has(name):
				return "unknown bake quality '%s' (low, medium, high, ultra)" % name
			lightmap.quality = QUALITIES[name]
		elif argument.begins_with(TEXEL_ARGUMENT):
			var scale := argument.trim_prefix(TEXEL_ARGUMENT).to_float()
			if scale <= 0.0:
				return "bad texel scale: %s" % argument
			lightmap.texel_scale = scale
	# Opening a scene makes the editor reimport the textures it now sees used in 3D. A bake that ends during
	# that cannot import its own lightmap ("reimport_files() recursively"), and the game would load the old one
	# (seen on a GPU, where MEDIUM takes 13 s; the cloud's 21 min bake always ended after the imports).
	if not await _wait_for_idle_filesystem():
		return "the editor was still importing after %d s" % IDLE_TIMEOUT_SECONDS
	print("BAKE START quality=%d texel_scale=%.3f" % [lightmap.quality, lightmap.texel_scale])

	# Last check before the bake starts: the scene and node we prepared are still the ones being edited.
	if EditorInterface.get_edited_scene_root() != root or not lightmap.is_inside_tree():
		return "the editor switched away from %s before the bake; nothing was baked" % scene_path
	var sky_environment := _environment_to_turn(lightmap)
	var saved_sky_rotation := Vector3.ZERO
	var started_unix := int(Time.get_unix_time_from_system())
	# Nothing may return or await between the turn and its undo: every exit below has the scene's own rotation.
	if sky_environment != null:
		saved_sky_rotation = sky_environment.sky_rotation
		sky_environment.sky_rotation = _half_turned(saved_sky_rotation)
	button.pressed.emit()  # blocks until the bake ends
	if sky_environment != null:
		sky_environment.sky_rotation = saved_sky_rotation
	await get_tree().process_frame
	lightmap.quality = saved_quality
	lightmap.texel_scale = saved_texel_scale
	# A failed bake leaves an older lightmap in place: only data written since the bake started counts, and
	# an error dialog fails it whatever the files say.
	var data := lightmap.light_data
	var dialog := _dialog_text()
	if not dialog.is_empty():
		return "the editor reported: %s" % dialog
	if data == null or data.get_user_count() == 0 or FileAccess.get_modified_time(data_path) < started_unix:
		return "the bake wrote no new lightmap"
	var error := EditorInterface.save_scene()
	if error != OK:
		return "cannot save the scene: %s" % error_string(error)
	# The saved file must be this scene and use this bake: save_scene() saves whatever scene is current, and a
	# switch between the check above and the save would leave the bake unsaved and save another scene instead.
	# Dependencies read the file in either format (.tscn or binary .scn); the time rules out an older save.
	var uses_data := false
	for dependency in ResourceLoader.get_dependencies(scene_path):
		uses_data = uses_data or dependency.split("::").has(data_path)
	if not uses_data or FileAccess.get_modified_time(scene_path) < started_unix:
		return "the saved %s does not use %s" % [scene_path, data_path]
	var stale := await _import_lightmaps(data)
	if not stale.is_empty():
		return "the new lightmap was not imported: %s" % ", ".join(stale)
	print("BAKE USERS %d textures %d" % [data.get_user_count(), data.lightmap_textures.size()])
	return ""


## True on engines whose lightmapper samples the environment 180 degrees off about the sky's Y axis: every version
## below 4.8. Fixed upstream by https://github.com/godotengine/godot/commit/1333bd6012 ("Fix lightmap sky sampling
## being incorrectly rotated by 180 degrees"). Our fork's `aaa/4.7` does not have that fix either, so stock and fork
## follow the same rule. Never backport it there without changing this: the sky would then be turned twice
## (`tests/test_bake_sky.py` catches that when run on the engine).
func _lightmapper_turns_sky() -> bool:
	return Engine.get_version_info().hex < 0x040800


## The environment whose sky must be turned for this bake, or null when there is nothing to correct.
func _environment_to_turn(lightmap: LightmapGI) -> Environment:
	if not _lightmapper_turns_sky():
		return null
	if lightmap.environment_mode == LightmapGI.ENVIRONMENT_MODE_CUSTOM_SKY:
		# The custom sky follows the LightmapGI's own basis, and turning the node would turn its lightmap data too.
		if lightmap.environment_custom_sky != null:
			push_warning("aaa_bake: this engine bakes a LightmapGI's custom sky 180 degrees off; not corrected")
			print("BAKE WARNING the custom sky's light is baked 180 degrees off by this engine; not corrected")
		return null
	if lightmap.environment_mode != LightmapGI.ENVIRONMENT_MODE_SCENE:
		return null
	# The same choice as LightmapGI::_bake: the world's environment, else its fallback.
	var world := lightmap.get_world_3d()
	var environment := world.environment if world.environment != null else world.fallback_environment
	if environment == null or environment.sky == null:
		return null
	print("BAKE SKY turned 180 degrees for the bake only: this engine's lightmapper reads the sky half a turn off")
	return environment


## `sky_rotation` with half a turn about the sky's own Y axis added. The bug turns a direction after the world-to-sky
## transform (the inverse of this basis), so the undo goes on the right, in sky space: right for tilted skies too.
func _half_turned(sky_rotation: Vector3) -> Vector3:
	return (Basis.from_euler(sky_rotation) * Basis(Vector3.UP, PI)).get_euler()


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
	# The scene dock looks up a node left selected after the scene is gone, and prints an error.
	EditorInterface.get_selection().clear()
	get_tree().quit(0 if ok else 1)
