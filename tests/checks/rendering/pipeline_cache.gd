extends Node3D
# The file of built pipelines is used again and not held in memory, and is started again once it is over its limit. Each part is a start of
# its own, so the scene starts itself: "build" is what such a start does. Needs a driver whose pipeline cache holds something: software
# Vulkan (lavapipe) keeps nothing in it, and then no file is ever written.

const KINDS := 60
const HEADER_BYTES := 48 # PipelineCacheHeader in the Vulkan driver. Its data size stands at byte 4.
const SHADER := "shader_type spatial;
uniform sampler2D paint;
void fragment() {
	vec3 sum = vec3(0.0);
	for (int i = 0; i < 9; i++) { sum += textureLod(paint, UV * float(i + %d), 0.0).rgb * sin(UV.x * %d.0 + float(i)); }
	ALBEDO = abs(sum) * 0.1;
}"
const MIB := 1024 * 1024

var _failed := false


func _ready() -> void:
	if "build" in OS.get_cmdline_user_args():
		await _build()
		return

	var limit: int = ProjectSettings.get_setting("rendering/rendering_device/pipeline_cache/max_size_mb", -1)
	for file: String in _files():
		DirAccess.remove_absolute(file)

	var first := _start()
	_expect(_files().size() == 1, "The first start leaves one file")
	if _files().is_empty():
		get_tree().quit(1)
		return
	var path := _files()[0]
	var size := _size(path)
	_expect(_whole(path), "Its header says how long it is")

	var second := _start()
	_expect(second.contains("Startup PSO cache (%.1f MiB)" % ((size - HEADER_BYTES) / float(MIB))), "The second start uses it")
	_expect((_memory(second) - _memory(first)) * MIB < size / 2.0, "It is not kept in memory")

	# A file that grew for months, with nothing but zeros where the pipelines of old versions would be.
	if limit > 0:
		var file := FileAccess.open(path, FileAccess.READ_WRITE)
		file.seek((limit + 1) * MIB)
		file.store_8(0)
		file.close()
		var third := _start()
		_expect(third.contains("is over its limit"), "A file over the limit is not read")
		_expect(_size(path) < 2 * size and _whole(path), "A small one takes its place")
	else:
		_expect(false, "There is a limit")

	print("%.1f MiB. Memory at the start: %.1f MiB without a file, %.1f with it" % [size / float(MIB), _memory(first), _memory(second)])
	print("FAIL" if _failed else "OK")
	get_tree().quit(1 if _failed else 0)


func _build() -> void:
	print("MEMORY %d" % OS.get_static_memory_usage())
	var camera := Camera3D.new()
	camera.position.z = 8
	add_child(camera)
	for i: int in KINDS:
		var shader := Shader.new()
		shader.code = SHADER % [i + 1, i + 1]
		var material := ShaderMaterial.new()
		material.shader = shader
		var box := MeshInstance3D.new()
		box.mesh = BoxMesh.new()
		box.material_override = material
		box.position = Vector3(i % 10 - 4.5, i / 10 - 3, 0)
		add_child(box)
	await get_tree().process_frame
	await get_tree().process_frame
	while RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_PENDING) > 0:
		await get_tree().process_frame
	get_tree().quit()


func _start() -> String:
	var output: Array = []
	var arguments := ["--path", ProjectSettings.globalize_path("res://"), "--verbose", "res://pipeline_cache.tscn", "--", "build"]
	OS.execute(OS.get_executable_path(), arguments, output, true)
	return output[0]


func _files() -> PackedStringArray:
	var files := PackedStringArray()
	for file: String in DirAccess.get_files_at("user://vulkan"):
		if file.begins_with("pipelines."):
			files.append("user://vulkan/" + file)
	return files


func _size(path: String) -> int:
	return FileAccess.get_size(path)


func _whole(path: String) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	file.seek(4)
	return file.get_32() == file.get_length() - HEADER_BYTES


func _memory(output: String) -> float:
	return output.get_slice("MEMORY ", 1).get_slice("\n", 0).to_int() / float(MIB)


func _expect(holds: bool, what: String) -> void:
	print("%s: %s" % ["yes" if holds else "NO", what])
	_failed = _failed or not holds
