extends SceneTree
## Puts a part on over another and takes it off again, many times, at every level, and counts what is left in memory.
##
##   godot --headless --path <project> --script res://addons/aaa_character/wear_check.gd -- <body folder> <under> <over> <times>

func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 4:
		push_error("usage: wear_check.gd -- <body folder> <under> <over> <times>")
		return quit(1)
	var body := AaaBody.from(args[0])
	root.add_child(body)
	body.set_process(false)
	var report := {"levels": body._levels.size(), "known": [], "objects": [], "memory": [], "same": true, "over_only": 0}
	for time in int(args[3]):
		body.wear(args[1], &"suit")
		body.wear(args[2], &"top")
		var first := {}
		for level: int in range(1, body._levels.size() + 1) + range(1, body._levels.size() + 1):
			body.show_level(level)
			var shown := (AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D")[0] as MeshInstance3D).mesh
			report.same = report.same and first.get(level, shown) == shown  # a level that comes back is not cut again
			first[level] = shown
		body.show_level(1)
		report.cut = body._cut.size()
		first.clear()
		body.wardrobe.take_off(&"suit").free()  # what is worn over it stays on for a moment
		report.over_only = maxi(report.over_only, body._cut.size())
		body.wardrobe.take_off(&"top").free()
		await process_frame
		await process_frame
		report.known.append(body._cut.size() + body._whole.size())
		report.objects.append(int(Performance.get_monitor(Performance.OBJECT_COUNT)))
		report.memory.append(int(OS.get_static_memory_usage()))
	print("BUILD WEAR ", JSON.stringify(report))
	quit(0)
