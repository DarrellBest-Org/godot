extends SceneTree
## What AaaCubeLut finds wrong with each .cube file in a folder ("" for nothing), for tests/test_lut_check.py:
##
##     godot --headless --path game --script res://addons/aaa_render/lut_parse_check.gd -- <folder>
##
## Prints "BUILD LUTPARSE {json}".


func _initialize() -> void:
	var folder := OS.get_cmdline_user_args()[0]
	var errors := {}
	for file in DirAccess.get_files_at(folder):
		if file.get_extension() == "cube":
			var table := AaaCubeLut.parse(FileAccess.get_file_as_string(folder.path_join(file)))
			errors[file.get_basename()] = table.get("error", "")
	print("BUILD LUTPARSE " + JSON.stringify(errors))
	quit()
