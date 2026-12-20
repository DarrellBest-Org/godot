extends SceneTree
## Saves a clay variant of a scene next to it (the scene plus the aaa_render addon's clay override), for the
## platform's lighting comparison (`aaa reference`):
##
##     godot --headless --path <project> --script clay_scene.gd -- res://slices/pool/pool.tscn
##
## Prints "BUILD CLAY <res:// path of the variant>" (<name>_clay.tscn; games gitignore *_clay.tscn).

const CLAY := "res://addons/aaa_render/clay_override.gd"


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty() or not ResourceLoader.exists(args[0]):
		push_error("usage: clay_scene.gd -- <res:// scene>")
		quit(1)
		return
	if not ResourceLoader.exists(CLAY):
		push_error("The project has no %s (the platform's aaa_render addon)." % CLAY)
		quit(1)
		return
	var source := args[0]
	var instance := (load(source) as PackedScene).instantiate()
	var clay: Node = (load(CLAY) as GDScript).new()
	clay.name = "ClayOverride"
	instance.add_child(clay)
	clay.owner = instance
	var packed := PackedScene.new()
	var target := source.get_basename() + "_clay.tscn"
	var error := packed.pack(instance)
	if error == OK:
		error = ResourceSaver.save(packed, target)
	instance.free()
	print("BUILD CLAY " + JSON.stringify({"ok": error == OK, "scene": target, "error": error}))
	quit(0 if error == OK else 1)
