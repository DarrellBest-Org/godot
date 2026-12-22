extends SceneTree
## Saves a clay variant of a scene next to it (the scene plus the aaa_render addon's clay override), for the
## platform's lighting comparison (`aaa reference`):
##
##     godot --headless --path <project> --script clay_scene.gd -- res://slices/pool/pool.tscn [keep-lightmap] [keep-glass]
##
## keep-lightmap leaves the source's lightmap on the variant (baked with the real albedos: quick, but the bounce light
## is not clay's); without it the variant must be baked before it is rendered, or it has no baked light at all.
## keep-glass keeps stained glass and the coloured light through it (AaaStainedGlass) instead of clearing it.
## Prints "BUILD CLAY <json>" with the variant's res:// path (<name>_clay.tscn; games gitignore *_clay.*) and how
## many LightmapGI nodes it has (none: there is nothing to bake).
##
## The variant is standalone, not inherited from the source scene: an editor lightmap bake of an inherited scene
## wrote the source's own lightmap files. Its LightmapGI starts empty, so a bake writes <name>_clay.lmbake, and the
## clay materials are applied before saving, so the editor (where the override's script does not run) bakes clay.

const CLAY := "res://addons/aaa_render/clay_override.gd"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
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
	# Nodes that change themselves in _ready (AaaStainedGlass) read this to stay out of the clay variant.
	var keep_glass := args.has("keep-glass")
	if not keep_glass:
		root.set_meta(&"aaa_clay", true)
	var instance := (load(source) as PackedScene).instantiate()
	root.add_child(instance)
	await process_frame  # generated dressing builds in _ready
	var clay: Node = (load(CLAY) as GDScript).new()
	clay.name = "ClayOverride"
	if keep_glass:
		clay.set(&"keep", PackedStringArray(["stained_glass"]))
	instance.add_child(clay)
	clay.owner = instance
	await process_frame  # the override applies a frame after it is ready
	await process_frame
	instance.scene_file_path = ""
	# Flatten: pack() saves nodes owned by the root and only links instanced scenes, so the clay set on nodes inside
	# them was lost and the editor bake (which reads this file) saw their real materials (362 of the pool's 478
	# surfaces). Owning them here and dropping the links saves each with its clay. Nodes with no owner (built in
	# _ready) stay unsaved, with everything under them: they are built again when the variant runs.
	# shortcut: a %UniqueName that collides once owned by the root loses its unique flag (Godot warns), so a script
	# using %Name in the variant would get null; no project here uses them; check for collisions if one does.
	var nodes := instance.find_children("*", "", true, false)
	for node in nodes:
		if node.owner != null and node.owner != instance:
			node.owner = instance
	for node in nodes:
		node.scene_file_path = ""
	var lightmaps := instance.find_children("*", "LightmapGI", true, false)
	if not args.has("keep-lightmap"):
		for lightmap: LightmapGI in lightmaps:
			lightmap.light_data = null
	var packed := PackedScene.new()
	var target := source.get_basename() + "_clay.tscn"
	var error := packed.pack(instance)
	if error == OK:
		error = ResourceSaver.save(packed, target)
	instance.free()
	print("BUILD CLAY " + JSON.stringify({"ok": error == OK, "scene": target, "error": error,
			"lightmaps": lightmaps.size()}))
	quit(0 if error == OK else 1)
