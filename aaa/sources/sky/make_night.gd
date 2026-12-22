extends SceneTree
## Packs what make_night.py wrote as the add-on's Images:
##
##     godot --headless --path game --script ../sources/sky/make_night.gd -- <folder of raw arrays>

const OUT := "res://addons/aaa_sky/data/"


func _initialize() -> void:
	var folder := OS.get_cmdline_user_args()[0]
	var stars := FileAccess.get_file_as_bytes(folder.path_join("stars.f32"))
	_save("stars", Image.create_from_data(256, stars.size() / 16 / 256, false, Image.FORMAT_RGBAF, stars))
	_save("milky_way", Image.create_from_data(1536, 768, false, Image.FORMAT_L8,
		FileAccess.get_file_as_bytes(folder.path_join("milky_way.u8"))))
	_save("moon", Image.create_from_data(1024, 512, false, Image.FORMAT_L8,
		FileAccess.get_file_as_bytes(folder.path_join("moon.u8"))))
	quit()


func _save(file: String, image: Image) -> void:
	var failed := ResourceSaver.save(image, OUT + file + ".res", ResourceSaver.FLAG_COMPRESS)
	if failed:
		push_error("%s: %s" % [file, error_string(failed)])
