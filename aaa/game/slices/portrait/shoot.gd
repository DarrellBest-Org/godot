extends SceneTree
## Pictures of heads under the portrait's light, for looking at a head or an expression while working on it:
##
##     godot --path game --script res://slices/portrait/shoot.gd --resolution 800x800 -- <out folder> <views> <heads> [face ...]
##
## Views and heads (folders) are lists with commas between them; a view may leave off its "view_1_" name's tail
## ("view_1"). A face is "name:expression=strength;...", "expression*" is both sides, "gaze=left/up" in degrees.
## Writes <head>_<face>_<view>.png. Without a face, the head at rest.


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 3:
		push_error("usage: shoot.gd -- <out folder> <views> <heads> [face ...]")
		quit(1)
		return
	AaaHair.at_once = true  # the pictures do not wait for it
	root.msaa_3d = Viewport.MSAA_4X
	root.positional_shadow_atlas_size = 4096
	root.set_positional_shadow_atlas_quadrant_subdiv(0, Viewport.SHADOW_ATLAS_QUADRANT_SUBDIV_1)
	RenderingServer.positional_soft_shadow_filter_set_quality(RenderingServer.SHADOW_QUALITY_SOFT_HIGH)
	DirAccess.make_dir_recursive_absolute(args[0])
	var portrait := (load("res://slices/portrait/portrait.tscn") as PackedScene).instantiate()
	root.add_child(portrait)
	var head := portrait.get_node("Head") as AaaHead
	var faces := args.slice(3) if args.size() > 3 else PackedStringArray(["rest:"])
	for folder in args[2].split(","):
		if head.folder != folder:
			head.folder = folder
		for face in faces:
			_make(head, face.get_slice(":", 1))
			for view in args[1].split(","):
				var camera := portrait.find_child(view + "*", true, false) as Camera3D
				if camera == null:
					push_error("no view %s" % view)
					continue
				camera.make_current()
				for i in 4:
					await RenderingServer.frame_post_draw
				var shot := "%s_%s_%s.png" % [folder.get_file(), face.get_slice(":", 0), view]
				root.get_texture().get_image().save_png(args[0].path_join(shot))
				print("SHOT %s" % shot)
	quit()


func _make(head: AaaHead, face: String) -> void:
	for expression in head.expressions():
		head.set_expression(expression, 0.0)
	head.gaze = Vector2.ZERO
	for part in face.split(";", false):
		var key := part.get_slice("=", 0)
		var value := part.get_slice("=", 1)
		if key == "gaze":
			head.gaze = Vector2(float(value.get_slice("/", 0)), float(value.get_slice("/", 1)))
		elif key.ends_with("*"):
			for side in ["_L", "_R"]:
				head.set_expression(key.trim_suffix("*") + side, float(value))
		else:
			head.set_expression(key, float(value))
