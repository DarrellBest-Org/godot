extends SceneTree
const Terrain = preload("res://addons/aaa_terrain/terrain.gd")
func _initialize() -> void:
	run.call_deferred()
func run() -> void:
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.async_tile_loads = false
	t.grid_size = Vector2i(160, 160)
	t.tile_cells = 8
	t.load_radius = 115.0
	t.unload_radius = 150.0
	t.max_gpu_slots = 255
	t.tile_budget_per_frame = 16
	root.add_child(t)
	t.set_generator(func(x: float, z: float): return x * 0.001 + z * 0.002)
	var samples := []
	var parity := []
	var points := [Vector3(240,20,240),Vector3(1040,20,1040),Vector3(240,20,1040),Vector3(1040,20,240)]
	for cycle in 12:
		var from: Vector3 = points[cycle % points.size()]
		var to: Vector3 = points[(cycle + 1) % points.size()]
		t.flush_streaming(from, 512)
		var before := t._loaded_tiles.keys()
		if before.size() < 240:
			push_error("not saturated")
			quit(2)
			return
		var started := Time.get_ticks_usec()
		var step := t.step(to, 1.0/60)
		var elapsed := Time.get_ticks_usec() - started
		samples.append(elapsed)
		var removed := []
		for c in before:
			if not t._loaded_tiles.has(c):
				removed.append(str(c))
		parity.append({"before":before.size(),"unloads":step.unloads,"loads":step.loads,"removed":removed})
	print("RESULT ", JSON.stringify({"us":samples,"parity":parity}))
	root.remove_child(t)
	t.free()
	quit()
