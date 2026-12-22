extends SceneTree
## Places tree stands headless and prints where the trees stand as one JSON line, for tests:
##
##     godot --headless --path game --script res://addons/aaa_foliage/tree_stand_check.gd


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var stats := {}
	for name: String in ["a", "b", "other", "crowded"]:
		var stand := AaaTreeStand.new()
		stand.models = [_model("leaves_x"), _model("bark")]
		stand.region = Vector2(20.0, 10.0)
		stand.count = 12 if name != "crowded" else 500
		stand.spacing = 1.5
		stand.stand_seed = 5 if name != "other" else 6
		stand.keep_out = [AABB(Vector3(-2.0, 0.0, -5.0), Vector3(4.0, 1.0, 10.0))] as Array[AABB]
		stand.cast_shadows = false
		root.add_child(stand)
		var trees := []
		for entry in stand.placements():
			var at := (entry[0] as Transform3D).origin
			trees.append([snappedf(at.x, 0.0001), snappedf(at.z, 0.0001), entry[1]])
		var leafy := 0
		var shadows := 0
		for tree in stand.get_children(true):
			var part := tree as MeshInstance3D
			leafy += int(part.get_surface_override_material(0) is ShaderMaterial)
			shadows += int(part.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
		stats[name] = {"trees": trees, "built": stand.get_child_count(true), "leafy": leafy, "shadows": shadows}
	print("BUILD STAND " + JSON.stringify(stats))
	quit(0)


func _model(material_name: String) -> PackedScene:
	var part := MeshInstance3D.new()
	var box := BoxMesh.new()
	var material := StandardMaterial3D.new()
	material.resource_name = material_name
	box.material = material
	part.mesh = box
	var scene := PackedScene.new()
	scene.pack(part)
	part.free()
	return scene
