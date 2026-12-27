class_name AaaWorldSource
extends RefCounted
## Where an AaaWorldStreamer gets its tiles: a manifest of cell -> scene path, a callable that makes them, or both (the
## manifest is asked first).
##
##   var source := AaaWorldSource.from_manifest("res://world/tiles.json")
##   source.procedural = func(cell: Vector2i) -> Node: return make_tile(cell)   # null: nothing there
##
## `procedural` runs on a worker thread unless the streamer's `instantiate_on_worker` is off: it may build nodes, but
## must not touch the scene tree.
##
## A manifest is JSON: {"cell_size": 128, "tiles": {"3,-7": "tile_3_-7.scn", ...}}; paths are res://, absolute, or
## relative to the manifest.

var cell_size := 0.0  ## The manifest's, or 0.
var scenes: Dictionary[Vector2i, String] = {}
var procedural := Callable()
## Optional, `func(cell: Vector2i) -> bool`: which cells `procedural` serves. Without it, all of them.
var procedural_has := Callable()
var error := ""  ## Why `from_manifest` failed.


static func from_manifest(path: String) -> AaaWorldSource:
	var source := AaaWorldSource.new()
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if parsed is not Dictionary or (parsed as Dictionary).get("tiles") is not Dictionary:
		source.error = "%s is not a tile manifest (JSON with \"tiles\")" % path
		return source
	source.cell_size = float((parsed as Dictionary).get("cell_size", 0.0))
	var folder := path.get_base_dir()
	var tiles: Dictionary = parsed["tiles"]
	for key: String in tiles:
		var parts := key.split(",")
		if parts.size() != 2 or not parts[0].is_valid_int() or not parts[1].is_valid_int():
			source.error = "%s: \"%s\" is not a cell (\"x,z\")" % [path, key]
			return source
		var scene := str(tiles[key])
		source.scenes[Vector2i(parts[0].to_int(), parts[1].to_int())] = (
			scene if scene.is_absolute_path() or scene.begins_with("uid://") else folder.path_join(scene)
		)
	return source


func has(cell: Vector2i) -> bool:
	if scenes.has(cell):
		return true
	return procedural.is_valid() and (not procedural_has.is_valid() or bool(procedural_has.call(cell)))


## The cell's scene, or "" when it is procedural.
func path(cell: Vector2i) -> String:
	return scenes.get(cell, "")
