extends SceneTree
## Writes a synthetic city as tile scenes, for measuring AaaWorldStreamer (`aaa world-stream`). Nothing is committed: the
## same arguments always give the same files.
##
##   godot --headless --path game --script res://slices/world/build_city.gd -- <folder> <cells a side> <cell size> <seed>
##
## A tile is 240 MeshInstance3D boxes in four blocks, two MultiMeshes of 100 boxes, a ground slab and eight box
## colliders: about 260 nodes. Its cells are centred on the world's origin.

const BLOCKS := 4
const BOXES := 60  # a block
const MULTI := 2
const INSTANCES := 100
const BODIES := 8


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var folder := args[0]
	var side := args[1].to_int()
	var size := args[2].to_float()
	var city_seed := args[3].to_int()
	DirAccess.make_dir_recursive_absolute(folder)
	var began := Time.get_ticks_msec()
	var tiles := {}
	var bytes := 0
	@warning_ignore("integer_division")
	var half := side / 2
	for i in range(-half, side - half):
		for j in range(-half, side - half):
			var file := "tile_%d_%d.tscn" % [i, j]
			var text := _tile(hash([city_seed, i, j]), size)
			bytes += text.length()
			var out := FileAccess.open(folder.path_join(file), FileAccess.WRITE)
			out.store_string(text)
			out.close()
			tiles["%d,%d" % [i, j]] = file
	var manifest := FileAccess.open(folder.path_join("manifest.json"), FileAccess.WRITE)
	manifest.store_string(JSON.stringify({"cell_size": size, "tiles": tiles}, "", true))
	manifest.close()
	print("BUILD CITY %s" % JSON.stringify({
		"tiles": tiles.size(), "nodes_per_tile": 2 + BLOCKS * (1 + BOXES) + MULTI + BODIES * 2, "bytes": bytes,
		"seconds": (Time.get_ticks_msec() - began) / 1000.0,
	}))
	quit(0)


func _tile(tile_seed: int, size: float) -> String:
	var rng := RandomNumberGenerator.new()
	rng.seed = tile_seed
	var lines := PackedStringArray(["[gd_scene format=3]"])
	for index in 4:
		var shade := rng.randf_range(0.35, 0.8)
		lines.append('[sub_resource type="StandardMaterial3D" id="mat%d"]\nalbedo_color = Color(%.3f, %.3f, %.3f, 1)' % [
			index, shade, shade * rng.randf_range(0.85, 1.0), shade * rng.randf_range(0.7, 1.0)])
		lines.append('[sub_resource type="BoxMesh" id="box%d"]\nmaterial = SubResource("mat%d")' % [index, index])
	lines.append('[sub_resource type="BoxShape3D" id="shape"]\nsize = Vector3(12, 20, 12)')
	for index in MULTI:
		var numbers := PackedStringArray()
		for instance in INSTANCES:
			numbers.append("0.6, 0, 0, %.2f, 0, 1.2, 0, 0.6, 0, 0, 0.6, %.2f" % [rng.randf() * size, rng.randf() * size])
		lines.append(
			'[sub_resource type="MultiMesh" id="multi%d"]\ntransform_format = 1\ninstance_count = %d\nmesh = SubResource("box%d")\nbuffer = PackedFloat32Array(%s)'
			% [index, INSTANCES, index, ", ".join(numbers)])
	lines.append('[node name="Tile" type="Node3D"]')
	lines.append('[node name="Ground" type="MeshInstance3D" parent="."]\ntransform = Transform3D(%.3f, 0, 0, 0, 0.5, 0, 0, 0, %.3f, %.3f, -0.25, %.3f)\nmesh = SubResource("box3")' % [
		size, size, size / 2, size / 2])
	for block in BLOCKS:
		lines.append('[node name="Block%d" type="Node3D" parent="."]' % block)
		for box in BOXES:
			var tall := rng.randf_range(3.0, 30.0)
			lines.append('[node name="Box%d" type="MeshInstance3D" parent="Block%d"]\ntransform = Transform3D(%.2f, 0, 0, 0, %.2f, 0, 0, 0, %.2f, %.2f, %.2f, %.2f)\nmesh = SubResource("box%d")' % [
				box, block, rng.randf_range(2.0, 9.0), tall, rng.randf_range(2.0, 9.0), rng.randf() * size, tall / 2,
				rng.randf() * size, box % 4])
	for index in MULTI:
		lines.append('[node name="Props%d" type="MultiMeshInstance3D" parent="."]\nmultimesh = SubResource("multi%d")' % [index, index])
	for index in BODIES:
		lines.append('[node name="Body%d" type="StaticBody3D" parent="."]\ntransform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, %.2f, 10, %.2f)' % [
			index, rng.randf() * size, rng.randf() * size])
		lines.append('[node name="Shape" type="CollisionShape3D" parent="Body%d"]\nshape = SubResource("shape")' % index)
	return "\n\n".join(lines) + "\n"
