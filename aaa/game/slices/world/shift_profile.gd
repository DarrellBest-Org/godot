extends SceneTree
## Where the time of an origin shift goes, on the synthetic city of build_city.gd (stock headless Godot has no profiler):
##
##   godot --headless --path game --script res://slices/world/shift_profile.gd -- <manifest.json> <radius> <rounds>
##
## For each variant the tiles within `radius` of the middle are put in the tree and moved `rounds` times by 700 m and back.
## Milliseconds, medians: `write` sets the positions (Godot marks every node below as moved), `notify` is the flush of
## NOTIFICATION_TRANSFORM_CHANGED (each mesh tells the rendering server, each body the physics server), `render` is the
## rendering server's upkeep of the moved instances (its culling tree), `physics` what the next physics step takes more
## than one before. Prints a line BUILD SHIFT {...} a variant.

const VARIANTS := [
	"as_is", "one_parent", "no_bodies", "no_meshes", "no_multimeshes", "hidden", "merged", "bare_nodes", "bodies_only",
	"half_tiles", "quarter_tiles", "flush_loop", "flush_call", "flush_render", "flush_render_8",
]


class Probe:
	extends Node
	## Its `_process` runs first, right after the flush that follows the signal `process_frame`; its `_physics_process`
	## last, right before the physics step.
	var written := 0
	var notify_ms := 0.0
	var render_ms := 0.0
	var step_ms := 0.0
	var _stepped := 0

	func _init() -> void:
		process_priority = -1000
		process_physics_priority = 1000

	func _process(_delta: float) -> void:
		var flushed := Time.get_ticks_usec()
		# Freeing an instance makes the rendering server take in all that was queued, as drawing would.
		RenderingServer.free_rid(RenderingServer.instance_create())
		render_ms = (Time.get_ticks_usec() - flushed) / 1000.0
		notify_ms = (flushed - written) / 1000.0

	func _physics_process(_delta: float) -> void:
		_stepped = Time.get_ticks_usec()

	func on_process_frame() -> void:
		step_ms = (Time.get_ticks_usec() - _stepped) / 1000.0


var _probe := Probe.new()


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var manifest: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	var size: float = manifest["cell_size"]
	var scenes: Array[PackedScene] = []
	var places: Array[Vector3] = []
	for cell in AaaWorldGrid.cells_within(0.0, 0.0, size, args[1].to_float()):
		var file: String = manifest["tiles"]["%d,%d" % [cell.x, cell.y]]
		scenes.append(load(args[0].get_base_dir().path_join(file)))
		places.append(Vector3(cell.x, 0, cell.y) * size)
	root.add_child(_probe)
	process_frame.connect(_probe.on_process_frame)
	var wanted := args[3].split(",") if args.size() > 3 else PackedStringArray(VARIANTS)
	for variant in wanted:
		await _measure(variant, scenes, places, args[2].to_int())
	quit(0)


func _measure(variant: String, scenes: Array[PackedScene], places: Array[Vector3], rounds: int) -> void:
	var world := Node3D.new()
	var tiles: Array[Node3D] = []
	var movers: Array[Array] = []
	var step := {"half_tiles": 2, "quarter_tiles": 4}.get(variant, 1) as int
	for index in range(0, scenes.size(), step):
		var tile := scenes[index].instantiate() as Node3D
		tile.position = places[index]
		_strip(tile, variant)
		world.add_child(tile)
		tiles.append(tile)
		movers.append(tile.find_children("*", "VisualInstance3D", true, false) + tile.find_children("*", "CollisionObject3D", true, false))
	root.add_child(world)
	var counts := {"nodes": 0, "meshes": 0, "bodies": 0}
	for node in world.find_children("*", "", true, false):
		counts["nodes"] += 1
		counts["meshes"] += int(node is GeometryInstance3D)
		counts["bodies"] += int(node is PhysicsBody3D)
	for frame in 20:
		await process_frame
	var phases := {"write": [], "notify": [], "render": [], "physics": []}
	var idle: Array[float] = []
	for index in rounds * 2:
		for frame in 8:
			await process_frame
		idle.append(_probe.step_ms)
		var by := Vector3(700, 0, 0) * (1.0 if index % 2 == 0 else -1.0)
		var began := Time.get_ticks_usec()
		if variant == "one_parent":
			world.position += by
		else:
			for index_2 in tiles.size():
				tiles[index_2].position += by
				if variant == "flush_call":
					tiles[index_2].propagate_call(&"force_update_transform")
				elif variant.begins_with("flush"):
					for node in movers[index_2]:
						node.force_update_transform()
					if variant == "flush_render" or variant == "flush_render_8" and index_2 % 8 == 7:
						RenderingServer.free_rid(RenderingServer.instance_create())
		_probe.written = Time.get_ticks_usec()
		phases["write"].append((_probe.written - began) / 1000.0)
		await process_frame
		phases["notify"].append(_probe.notify_ms)
		phases["render"].append(_probe.render_ms)
		phases["physics"].append(_probe.step_ms)
	var report := {"variant": variant, "tiles": tiles.size()}
	report.merge(counts)
	for phase: String in phases:
		report[phase] = snappedf(_median(phases[phase]), 0.01)
	report["physics"] = snappedf(report["physics"] - _median(idle), 0.01)
	report["total"] = snappedf(report["write"] + report["notify"] + report["render"] + report["physics"], 0.01)
	print("BUILD SHIFT %s" % JSON.stringify(report))
	world.free()
	await process_frame


static func _median(values: Array) -> float:
	values.sort()
	return values[values.size() / 2]


static func _strip(tile: Node3D, variant: String) -> void:
	var doomed: Array[Node] = []
	for node in tile.find_children("*", "Node3D", true, false):
		var multi := node is MultiMeshInstance3D
		var mesh := node is MeshInstance3D
		var body := node is PhysicsBody3D
		if (
			body and variant in ["no_bodies"]
			or mesh and variant in ["no_meshes", "bodies_only"]
			or multi and variant in ["no_multimeshes", "bodies_only"]
		):
			doomed.append(node)
	for node in doomed:
		node.free()
	if variant == "hidden":
		tile.visible = false
	elif variant == "merged":
		_merge(tile)
	elif variant == "bare_nodes":
		for node in tile.find_children("*", "VisualInstance3D", true, false):
			node.replace_by(Node3D.new())
			node.free()
		for body in tile.find_children("*", "PhysicsBody3D", true, false):
			body.free()


## The tile's boxes as one MultiMesh a mesh: 240 nodes become 4.
static func _merge(tile: Node3D) -> void:
	var sets: Dictionary[Mesh, Array] = {}
	for node: MeshInstance3D in tile.find_children("Box*", "MeshInstance3D", true, false):
		sets.get_or_add(node.mesh, []).append(node.transform)
		node.free()
	for mesh in sets:
		var multi := MultiMesh.new()
		multi.transform_format = MultiMesh.TRANSFORM_3D
		multi.mesh = mesh
		multi.instance_count = sets[mesh].size()
		for index in sets[mesh].size():
			multi.set_instance_transform(index, sets[mesh][index])
		var holder := MultiMeshInstance3D.new()
		holder.multimesh = multi
		tile.add_child(holder)
