extends SceneTree
## Loads the level the way a game does and prints what each object ended up as.


func _initialize() -> void:
	var packed := load("res://level.tscn") as PackedScene
	if packed == null:
		push_error("level.tscn does not load")
		quit(1)
		return
	var level := packed.instantiate()
	root.add_child(level)
	var crate := level.get_node("Crate") as MeshInstance3D
	var lamp := level.get_node("Lamp") as OmniLight3D
	print("BUILD SPLIT_LEVEL ", JSON.stringify({
		"objects": level.get_children().map(func(node: Node) -> String: return node.name),
		"crate_position": [crate.position.x, crate.position.y, crate.position.z],
		"lamp_energy": lamp.light_energy,
	}))
	quit()
