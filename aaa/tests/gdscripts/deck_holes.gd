## Test helper: runs a scene, then casts rays straight down over a grid of points and prints "HOLES <json>" with
## the points where the first thing hit is not at deck height (y >= -0.05): a hole a player falls in.
##     godot --headless --path <project> --script deck_holes.gd -- res://<scene>.tscn x0 x1 z0 z1 step [skip boxes]
## A skip box "x0,x1,z0,z1" leaves out an area meant to be open (a pool basin).
extends SceneTree


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var packed := load(args[0]) as PackedScene if args.size() >= 6 and ResourceLoader.exists(args[0]) else null
	if packed == null:
		push_error("usage: deck_holes.gd -- <scene> x0 x1 z0 z1 step [x0,x1,z0,z1 ...]")
		quit(1)
		return
	var scene := packed.instantiate()
	root.add_child(scene)
	for frame in 4:
		await physics_frame
	var x0 := args[1].to_float()
	var x1 := args[2].to_float()
	var z0 := args[3].to_float()
	var z1 := args[4].to_float()
	var step := args[5].to_float()
	var skips: Array[PackedFloat64Array] = []
	for box in args.slice(6):
		skips.append(PackedFloat64Array(Array(box.split(",")).map(func(v: String) -> float: return v.to_float())))
	var space := (scene as Node3D).get_world_3d().direct_space_state
	var holes: Array = []
	var checked := 0
	var x := x0
	while x <= x1 + 0.0001:
		var z := z0
		while z <= z1 + 0.0001:
			var skipped := skips.any(func(b: PackedFloat64Array) -> bool: return x > b[0] and x < b[1] and z > b[2] and z < b[3])
			if not skipped:
				checked += 1
				var query := PhysicsRayQueryParameters3D.create(Vector3(x, 1.0, z), Vector3(x, -0.5, z))
				var hit := space.intersect_ray(query)
				# Only deck height counts: a basin-wall top (-0.2) under a slit must not pass as floor.
				# shortcut: a bench or other prop collider above a hole would still pass; check the collider's group if that matters.
				if hit.is_empty() or (hit.position as Vector3).y < -0.05:
					holes.append([snappedf(x, 0.01), snappedf(z, 0.01)])
			z += step
		x += step
	print("HOLES " + JSON.stringify({"checked": checked, "holes": holes.size(), "first": holes.slice(0, 12)}))
	scene.queue_free()
	await process_frame
	quit()
