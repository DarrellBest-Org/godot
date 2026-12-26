class_name AaaPcgSource
extends AaaWorldSource
## Lets an AaaWorldStreamer dress the world with an AaaPcgGraph round a moving player: each tile is the graph evaluated
## over its cell, on a worker thread, and the streamer adds the nodes within its frame budget and lets them go again.
##
##   streamer.cell_size = 32.0
##   streamer.source = AaaPcgSource.create(graph, streamer.cell_size, AaaPcgGround.from_callable(height_at))
##
## Cells meet without gaps or doubles, whatever way the player came (see AaaPcgGraph). A tile's root carries the
## AaaPcgGraph.Result, in world space, as the metadata `pcg_result`: the ids that AaaPcgEdits needs.
##
## Worker threads read the graph, its curves and what the ground's callables touch: do not change them while it streams,
## make a new source instead. A physics ground is refused for that reason. The streamer's `anchor` must stay at (0, 0).

const PcgGraph := preload("res://addons/aaa_pcg/pcg_graph.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")
const PcgEdits := preload("res://addons/aaa_pcg/pcg_edits.gd")

var _maker := _Maker.new()


## Everything a tile needs. Apart from the source, so that `procedural` keeps it alive while a job runs.
class _Maker:
	extends RefCounted
	# Without a renderer, two threads that create MultiMeshes at once mix up their RIDs (Godot 4.7.2).
	static var _spawning := Mutex.new()
	var graph: PcgGraph
	var ground: PcgGround
	var side := 0.0
	var edits: PcgEdits
	var lock := Mutex.new()

	func make(cell: Vector2i) -> Node:
		lock.lock()
		var using := edits
		lock.unlock()
		var corner := Vector2(cell) * side
		var result := graph.evaluate(Rect2(corner, Vector2(cell + Vector2i.ONE) * side - corner), ground, using)
		if not result.ok or result.point_count() == 0:
			return null
		var root := Node3D.new()
		root.set_meta(&"pcg_result", result)
		_spawning.lock()
		for key: StringName in result.outputs:
			var batch: Dictionary = (result.outputs[key] as Dictionary).duplicate()
			var local: PackedFloat32Array = (batch["transforms"] as PackedFloat32Array).duplicate()
			for at in range(0, local.size(), 12):
				local[at + 3] -= corner.x
				local[at + 11] -= corner.y
			batch["transforms"] = local
			batch["node"].call(&"spawn_batch", root, batch)
		_spawning.unlock()
		return root


## `error` says why a graph cannot be used; such a source has no tiles.
static func create(graph: PcgGraph, tile_size: float, ground: PcgGround = null, edits: PcgEdits = null) -> AaaPcgSource:
	var source := AaaPcgSource.new()
	source.cell_size = tile_size
	var errors := graph.validate()
	if tile_size <= 0.0:
		errors.append("The tile size must be more than 0 m (got %s)." % tile_size)
	if ground != null and not ground.is_thread_safe():
		errors.append("Worker threads cannot read a physics ground: use AaaPcgGround.from_callable.")
	if not errors.is_empty():
		source.error = errors[0]
		return source
	for node in graph.nodes:
		var curve := node.get(&"curve") as Curve3D
		if curve != null:
			curve.get_baked_points()  # bakes on first use, which two threads must not do at once
	var maker := source._maker
	maker.graph = graph
	maker.ground = ground if ground != null else PcgGround.flat()
	maker.side = tile_size
	source.set_edits(edits)
	source.procedural = func(cell: Vector2i) -> Node: return maker.make(cell)
	return source


## Takes a copy of `edits` for the tiles made from now on. Tiles that are there already stay as they are.
func set_edits(edits: PcgEdits) -> void:
	var copy: PcgEdits = null if edits == null else edits.duplicate(true)
	_maker.lock.lock()
	_maker.edits = copy
	_maker.lock.unlock()
