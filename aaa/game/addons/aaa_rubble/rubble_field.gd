@tool
extends Node3D
## A pile of rubble from up to millions of fragments, cheap enough to draw: the pile is filled as a volume,
## then every fragment buried deeper than its own size is dropped (nobody can see it), and what is left is
## drawn with MultiMesh in cells. Fragments come in three classes by size:
##
## - large: casts shadows, always drawn;
## - medium: no shadow (scanned pieces cast one near the camera), drawn up to `medium_range` meters;
## - small: no shadow, drawn up to `small_range` meters, fading out.
##
## Placement is deterministic for a `seed`, so a pile looks the same on every machine and in every test.
## LightmapGI does not bake MultiMesh instances; the fragments take their light from the bake's probes.
## Collision: a pile at least `collision_min_height` tall gets a static body, a surface following `height_at` (so
## players climb the heap instead of walking through it), plus a hull per large fragment lying loose on the floor.
## Medium and small pieces have none. Thin litter stays walk-through.

## Footprint of the pile (meters, X and Z): an ellipse with these diameters. Loose pieces spread a little past it.
@export var footprint := Vector2(4.0, 3.0)
@export var peak_height := 1.2
## Spread over the whole rectangle of `footprint` instead of the ellipse in it: for thin litter on a floor.
@export var rectangular := false
## Banked against a wall along the footprint's -Z edge: highest at the wall and falling away from it, `footprint.y` deep.
## Turn the node so its -Z points at the wall.
@export var banked := false
## How far the heap departs from a smooth dome: lobes in its outline, humps and hollows on top.
@export_range(0.0, 1.0, 0.01) var lumpiness := 0.5
@export var seed := 1
## Fragments the volume is filled with, before the buried ones are dropped. The environment variable
## AAA_RUBBLE_SCALE multiplies it (tests and slow machines use a fraction; the default is 1).
@export_range(1, 5000000) var fragment_count := 20000
@export_range(0.005, 5.0, 0.001, "or_greater") var size_min := 0.03
@export_range(0.005, 10.0, 0.001, "or_greater") var size_max := 0.6
## Power-law exponent of the size distribution: higher means more small pieces (crushed concrete is ~2.5).
@export_range(0.0, 6.0, 0.05) var size_exponent := 2.5
@export var large_size := 0.25
@export var small_size := 0.08
@export var medium_range := 60.0
@export var small_range := 15.0
## Leaves out the pieces of a heap that others cover from every side, more than half of them.
@export var skip_covered := true
## From this distance (meters) a heap is drawn as its `far_pieces` biggest pieces in their simplest shapes, lying on one
## mesh made from the rest: about fifteen thousand triangles instead of hundreds of thousands. 0: never. Thin litter has no
## such version; its crumbs and pieces end at their own ranges.
@export_range(0.0, 200.0, 0.5, "or_greater") var far_range := 30.0
@export_range(0, 5000) var far_pieces := 600
## Share of loose fragments scattered on the floor around the pile, outside the footprint.
@export_range(0.0, 0.5) var spill := 0.08
## Side of the square cells the pieces are drawn in (meters), one multimesh a cell, class, kind and shape. 0: worked out
## for each of those from its pieces (see `_split`), so a thin scatter is a few dozen draw calls however wide it is.
@export_range(0.0, 100.0, 0.5, "or_greater") var cell_size := 0.0
## How much the fragments gather in drifts and clumps instead of spreading evenly (0 even). Thin litter spread
## evenly read as confetti from a distance; real debris lies in drifts swept by water and feet.
@export_range(0.0, 1.0, 0.01) var patchiness := 0.0
## Thickness of concrete chunks relative to the default (0.65 of their size): lower gives flatter lumps.
@export_range(0.05, 1.0, 0.01) var thickness := 0.65
## A soil bank (addons/aaa_drift) this debris lies in: pieces rest on its surface, a little sunk.
@export var soil: NodePath
## With `soil`: the share of the thin litter that stays on open floor, away from the banked soil. The rest lies where
## sweeping, water and falling put it, at walls and in corners.
@export_range(0.0, 1.0, 0.01) var open_share := 0.12
## Scenes with one photogrammetry model each, used for the concrete lumps instead of the cut boxes (colour from
## `concrete_color`). Simplified when the field generates: large pieces to `scan_triangles`, the smaller classes to
## the shares of it in SCAN_DETAIL (a 1 cm crumb covers a few pixels; full detail there cost most of a frame's triangles).
@export var scan_scenes: Array[PackedScene] = []
@export_range(20, 5000) var scan_triangles := 260
## Sets of scanned broken pieces (`rubble_piece_set.gd`; brick and stucco ones are in `pieces/`), used instead of the cut
## boxes of their kind. Each keeps its real size, so `size_max` past the largest of a set changes nothing.
@export var piece_sets: Array[Resource] = []:
	set(value):
		piece_sets = value
		for pieces in value:  # made here, on the main thread, so `prepare_offline_data` finds them ready
			if pieces != null:
				pieces.pieces()
## How many handfuls of fine litter (grit, splinters, paper, and a rag here and there) lie on a square meter of the heap, with
## a set of them in `piece_sets` (`pieces/litter.tres`). They thin out on the floor round it.
@export_range(0.0, 100.0, 0.5, "or_greater") var litter_density := 20.0
## What the rags were.
@export var cloth_colors := PackedColorArray([Color(0.25, 0.32, 0.43), Color(0.62, 0.58, 0.5), Color(0.5, 0.2, 0.17),
		Color(0.2, 0.2, 0.21), Color(0.72, 0.71, 0.68), Color(0.36, 0.4, 0.3)])
## A soft dark blot under each piece from this size (meters) that lies on the floor. 0: none.
@export_range(0.0, 1.0, 0.005) var contact_min_size := 0.02
## What the pile is made of: shares of concrete chunks, plaster slabs, ceramic tile shards, bricks, timber and clay roof tile
## (normalized). The last two have no cut shape: their share counts only with a set of them in `piece_sets`.
## Each kind is a convex piece cut from its real stock by random fracture planes, so it has finished faces (paint,
## glaze, brick skin) and broken ones (core, biscuit, fired clay), and it lies at rest on its broad side.
@export var kind_shares := PackedFloat32Array([0.35, 0.3, 0.2, 0.15])
## Paint on the plaster slabs' finished face, picked at random.
@export var paint_colors := PackedColorArray([Color(0.86, 0.82, 0.72), Color(0.78, 0.8, 0.74)])
## Glaze colours of the tile shards, picked at random.
@export var glaze_colors := PackedColorArray([Color(0.6, 0.75, 0.68), Color(0.85, 0.86, 0.82)])
## Fired clay of the bricks and the grey of the concrete, each varied per piece.
@export var brick_color := Color(0.56, 0.29, 0.19)
@export var roof_tile_color := Color(0.54, 0.34, 0.25)
## The granules of composition shingles.
@export var shingle_color := Color(0.33, 0.325, 0.33)
@export var concrete_color := Color(0.6, 0.59, 0.56)
## Material of the fragments. Empty: the add-on's own (rubble_kit.gdshader), which reads each piece's kind, its
## finished and broken faces and how deep it lies in the heap.
@export var material: Material
## 0 dry, 1 soaked: darker, glossier pieces and mud instead of pale dust.
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## A bed of dust and grit under the pile and a little past it (a Decal), so the heap sits in its own debris instead
## of on a clean floor. Optional textures: a normal map (a gravel or debris scan) and an ORM map for its grain.
@export var dust_bed := true
@export var dust_color := Color(0.5, 0.48, 0.44)
@export var dust_normal: Texture2D
@export var dust_orm: Texture2D
## Piles lower than this (meters) get no collision. 0 gives every pile a body.
@export_range(0.0, 10.0, 0.01, "or_greater") var collision_min_height := 0.1
## Footstep surface of the collision body (`aaa_surface` meta, read by addons/aaa_audio/footsteps.gd); a surface
## with no sound set of its own plays the default steps. Without it, steps on a heap in a wet basin sounded as water.
@export var surface := "rubble"

const HeapFill := preload("res://addons/aaa_rubble/heap_fill.gd")
const VARIANTS := 3
## Render layer of the debris (19), so the dust bed's Decal can leave it out: printed on the pieces, the bed's grain read
## as wrinkled cloth over planks and stones. Cameras and lights see every layer unless told otherwise.
const DEBRIS_LAYER := 1 << 18
## Render layer of the small pieces (18), so a floor's mirror can leave them out (`mirror_layers` of planar_reflection.gd).
const CRUMB_LAYER := 1 << 17
## A heap's piece is left out when others cover it everywhere by this much (meters), on a grid of COVER_CELL.
const COVER_MARGIN := 0.02
const COVER_CELL := 0.02
const COVER_SHARE := 0.75
## With `cell_size` 0: a batch of pieces is halved while it has more than CELL_TRIANGLES (what culling the half out of
## view must save to be worth a draw call) or is wider than CELL_WIDEST, but never into cells narrower than CELL_NARROWEST.
const CELL_TRIANGLES := 8000
const CELL_WIDEST := 24.0
const CELL_NARROWEST := 4.0
## Vertex spacing of the distant mesh (meters), widened so a side has no more than FAR_STEPS cells.
const FAR_CELL := 0.1
const FAR_STEPS := 48
## How far under its highest pieces the heap's body lies (meters).
const BODY_DEPTH := 0.02
## With scanned pieces the body is fines (`heap_fill.gd`), this much of the way from their scan's own colour to the pieces'.
const FINES_TINT := 0.8
const FINES_SHADE := 1.15  # crushed plaster and cement are paler than the pieces they came from
const FINES_COLOR := Color(0.576, 0.528, 0.475)  # the mean of the scan
const FINES_STEPS := 96  # they are seen close, so a wide heap gets a finer grid than FAR_STEPS
## The near pieces fade out over this last share of `far_range`; the distant version is there from its start, so the heap
## never shows through.
const FAR_FADE := 0.1
const CLASSES: Array[String] = ["large", "medium", "small"]
enum Kind { CONCRETE, PLASTER, TILE, BRICK, TIMBER, ROOF_TILE, LITTER, SHINGLE }
const KINDS := 4  # the first ones have cut shapes, the rest come only from `piece_sets`, litter by `litter_density`
## Detail of the scanned lumps per class (CLASSES), as a share of `scan_triangles`.
const SCAN_DETAIL: Array[float] = [1.0, 0.3, 0.12]
## Face tags in the meshes' UV.x: broken (a fracture), finished front, back, finished side.
const BROKEN := 0.0
const FRONT := 1.0
const BACK := 2.0
const SIDE := 3.0
## A real brick and tile, meters.
const BRICK_SIZE := Vector3(0.215, 0.065, 0.1025)
const TILE_SIZE := 0.15
const TILE_THICKNESS := 0.009
const BATCH_FINEST: Array[int] = [0, 0, 1]  # the finest version a class of scanned pieces is drawn in
const MEDIUM_SHADE_RANGE := 12.0  # how far from a cell's edge its medium scanned pieces cast shadows (m)
const PIECE_FIT := 1.35  # a scanned piece serves sizes up to this many times its own, and down to that share
const SCAN_SHADER := "res://addons/aaa_rubble/rubble_scan.gdshader"
const CONTACT_SHADER := "res://addons/aaa_rubble/rubble_contact.gdshader"
const FINES_ALBEDO := "res://addons/aaa_rubble/pieces/fines_albedo.jpg"
const FINES_NORMAL := "res://addons/aaa_rubble/pieces/fines_normal.jpg"
const FINES_SIZE := 1.2  # meters the fines' scan covers: its stones shrunk to crumbs
## Litter lies as far as this many times the footprint, on the flattest of LITTER_TRIES places (rags look at more),
## never over a gap of LITTER_GAP (m).
const LITTER_REACH := 1.15
const LITTER_TRIES := 3
const LITTER_GAP := 0.09
const KIT_SHADER := "res://addons/aaa_rubble/rubble_kit.gdshader"
## Resolution of the pile's collision surface: rings from the middle out, and segments around.
const SURFACE_RINGS := 10
const SURFACE_SEGMENTS := 32

var stats: Dictionary = {}
var _shape_noise: FastNoiseLite
var _pieces: Array[Dictionary] = []  # of `piece_sets`; their shape numbers follow the kit's KINDS * VARIANTS
var _pending_body: StaticBody3D  # the collision `apply_prepared_step` is still building, not in the tree yet


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_drop_pending_body()


func _ready() -> void:
	add_to_group(&"aaa_state")
	if not has_meta(&"aaa_defer_generate"):
		generate()


## Thread-safe offline preparation of fragment buffers, dust-bed Image, and collision faces (no SceneTree or GPU calls).
## Pair with `apply_prepared_step()` on the main thread to build the pile across several frames without a main-thread hitch.
## The same pile as `generate()` (`fracture_check.gd` compares them) for a plain field: no scans, no `soil` bank and no
## distant version (`far_range` 0).
func prepare_offline_data() -> Dictionary:
	var started := Time.get_ticks_usec()
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	var face_sets := _fragment_face_sets(rng)
	_pieces = _gather_pieces()
	var shapes := _shape_count()
	var shape_noise := _heap_noise()
	var heap := _scatter(rng, shape_noise, null, false)
	var buffers: Dictionary[Vector3i, PackedFloat32Array] = heap["buffers"]
	var batches: Dictionary[int, PackedInt32Array] = {}
	buffers = _batched(buffers, batches)
	var shades := _shades(buffers)
	if cell_size <= 0.0:
		var each: Dictionary[int, int] = {}
		for key: Vector3i in buffers:
			each[key.z] = 0
			var index := key.z % shapes
			if index >= KINDS * VARIANTS:
				each[key.z] = _batch_share(key.z, batches[key.z])
				continue
			for face: Array in face_sets[index]:
				each[key.z] += maxi((face[0] as PackedVector3Array).size() - 2, 0)
		buffers = _split(buffers, each)
	var keys := buffers.keys()
	keys.sort()
	var fingerprint := 0
	for key: Vector3i in keys:
		fingerprint = hash([fingerprint, key, hash(buffers[key])])
	var dust_img: Image = _dust_bed_image() if dust_bed else null
	var col_faces := _collision_surface_faces(shape_noise) if peak_height >= collision_min_height else PackedVector3Array()
	var loose_hulls: Array[PackedVector3Array] = []
	if peak_height >= collision_min_height:
		for entry: Array in heap["loose_large"]:
			var at: Transform3D = entry[1]
			if entry[0] >= KINDS * VARIANTS:
				loose_hulls.append(at * (_pieces[entry[0] - KINDS * VARIANTS]["hull"] as PackedVector3Array))
				continue
			var pts := PackedVector3Array()
			for face: Array in face_sets[int(entry[0])]:
				for p: Vector3 in face[0]:
					pts.append(at * p)
			loose_hulls.append(pts)
	return {
		"started": started, "count": heap["count"], "face_sets": face_sets, "shape_noise": shape_noise,
		"buffers": buffers, "batches": batches, "shades": shades, "keys": keys,
		"fingerprint": fingerprint, "counts": heap["counts"],
		"kind_counts": heap["kind_counts"], "hidden": heap["hidden"], "thinned": heap["thinned"],
		"litter": heap["litter"], "contacts": heap["contacts"], "dust_image": dust_img,
		"collision_faces": col_faces, "loose_hulls": loose_hulls,
	}


## Incrementally builds scene nodes from `prepare_offline_data()` on the main thread; returns true once complete.
@warning_ignore("integer_division")
func apply_prepared_step(data: Dictionary, state: Dictionary) -> bool:
	if not state.has("stage"):
		_drop_pending_body()
		for child in get_children():
			if child.has_meta(&"aaa_rubble"):
				remove_child(child)
				child.queue_free()
		_shape_noise = data["shape_noise"]
		var meshes: Dictionary[int, Mesh] = {}  # by class and shape, as the keys have them
		var fills: Dictionary[int, Material] = {}
		var face_sets: Array = data["face_sets"]
		for key: Vector3i in data["keys"]:
			var index: int = key.z % _shape_count()
			if meshes.has(key.z):
				continue
			if index >= KINDS * VARIANTS:
				var pieces: Resource = _pieces[index - KINDS * VARIANTS]["set"]
				var size_class: int = key.z / _shape_count()
				meshes[key.z] = pieces.batch_mesh(data["batches"][key.z], BATCH_FINEST[size_class], _longest_of(size_class))
				fills[key.z] = wetted(pieces.fill(), wetness)
			else:
				meshes[key.z] = _mesh_from_faces(face_sets[index])
		state["meshes"] = meshes
		state["fills"] = fills
		state["fill"] = wetted(material if material != null else _kit_material(), wetness)
		state["cell_cursor"] = 0
		state["hull_cursor"] = 0
		state["triangles"] = 0
		state["stage"] = 0
		return false
	var stage := int(state["stage"])
	if stage == 0:
		var keys: Array = data["keys"]
		var buffers: Dictionary = data["buffers"]
		var meshes: Dictionary = state["meshes"]
		var fill: Material = state["fill"]
		var cursor := int(state["cell_cursor"])
		var end_i := mini(cursor + 4, keys.size())
		var tris := int(state["triangles"])
		for i in range(cursor, end_i):
			var key: Vector3i = keys[i]
			var mesh: Mesh = meshes[key.z]
			tris += _triangles(mesh) * ((buffers[key] as PackedFloat32Array).size() / 20)
			add_child(_ranged_cell(key, buffers[key], mesh, (state["fills"] as Dictionary).get(key.z, fill)))
		state["triangles"] = tris
		state["cell_cursor"] = end_i
		if end_i >= keys.size():
			state["stage"] = 1
		return false
	if stage == 1:
		_add_shades(data["shades"])
		var contacts: PackedFloat32Array = data["contacts"]
		if not contacts.is_empty():
			add_child(_contact_blots(contacts))
		state["stage"] = 2
		return false
	if stage == 2:
		if data["dust_image"] != null:
			add_child(_dust_bed_from_image(data["dust_image"] as Image))
		state["stage"] = 3
		return false
	if stage == 3:
		var faces: PackedVector3Array = data["collision_faces"]
		if faces.is_empty():
			_finish_prepared_stats(data, int(state["triangles"]), 0, 0)
			return true
		var body := StaticBody3D.new()
		body.name = "Collision"
		body.set_meta(&"aaa_rubble", true)
		body.set_meta(&"aaa_surface", surface)
		body.add_to_group(&"aaa_no_reference")
		var surf_shape := ConcavePolygonShape3D.new()
		surf_shape.set_faces(faces)
		var shape := CollisionShape3D.new()
		shape.name = "Surface"
		shape.shape = surf_shape
		body.add_child(shape)
		_pending_body = body
		state["stage"] = 4
		return false
	if stage == 4:
		var hulls: Array = data["loose_hulls"]
		var hcur := int(state["hull_cursor"])
		var hend := mini(hcur + 6, hulls.size())
		for i in range(hcur, hend):
			var hull := ConvexPolygonShape3D.new()
			hull.points = hulls[i] as PackedVector3Array
			var piece := CollisionShape3D.new()
			piece.name = "Piece%d" % _pending_body.get_child_count()
			piece.shape = hull
			_pending_body.add_child(piece)
		state["hull_cursor"] = hend
		if hend >= hulls.size():
			state["stage"] = 5
		return false
	if stage == 5:
		var faces: PackedVector3Array = data["collision_faces"]
		var hulls: Array = data["loose_hulls"]
		add_child(_pending_body)
		_pending_body = null
		_finish_prepared_stats(data, int(state["triangles"]), faces.size() / 3, hulls.size())
		return true
	return true


## Frees the collision of a pile that was not finished: nothing else holds it.
func _drop_pending_body() -> void:
	if _pending_body != null:
		_pending_body.free()
		_pending_body = null


@warning_ignore("integer_division")
func _finish_prepared_stats(data: Dictionary, triangles: int, col_tris: int, col_hulls: int) -> void:
	var counts: Dictionary = data["counts"]
	var kind_counts: PackedInt32Array = data["kind_counts"]
	stats = {
		"requested": int(data["count"]),
		"fingerprint": str(data["fingerprint"]),
		"drawn": counts["large"] + counts["medium"] + counts["small"],
		"hidden": int(data["hidden"]),
		"thinned": int(data["thinned"]),
		"large": counts["large"],
		"medium": counts["medium"],
		"small": counts["small"],
		"multimeshes": (data["keys"] as Array).size(),
		"triangles": triangles,
		"far_triangles": 0,
		"litter": int(data["litter"]),
		"contacts": (data["contacts"] as PackedFloat32Array).size() / 16,
		"scans": 0,
		"pieces": _pieces.size(),
		"kinds": {
			"concrete": kind_counts[Kind.CONCRETE], "plaster": kind_counts[Kind.PLASTER],
			"tile": kind_counts[Kind.TILE], "brick": kind_counts[Kind.BRICK], "timber": kind_counts[Kind.TIMBER],
			"roof_tile": kind_counts[Kind.ROOF_TILE],
			"shingle": kind_counts[Kind.SHINGLE],
		},
		"collision_triangles": col_tris,
		"collision_hulls": col_hulls,
		"seconds": (Time.get_ticks_usec() - int(data["started"])) / 1000000.0,
	}


## Where every piece lies, with the hidden ones left out: "buffers" by (cell x, cell z, class and shape packed), 20 floats a
## piece. Makes no nodes and asks the engine for nothing, so a thread can run it when `bank` is null.
func _scatter(rng: RandomNumberGenerator, shape_noise: FastNoiseLite, bank: Node, scanned_lumps: bool) -> Dictionary:
	var shapes := _shape_count()
	var size_low := maxf(size_min, 0.001)
	var size_high := maxf(size_max, size_low * 1.001)
	var cell := maxf(cell_size, 0.1) if cell_size > 0.0 else INF  # INF: one cell for now, split at the end
	var share := float(OS.get_environment("AAA_RUBBLE_SCALE")) if OS.has_environment("AAA_RUBBLE_SCALE") else 1.0
	var count := maxi(0, roundi(fragment_count * clampf(share, 0.0, 1.0)))
	var contacts := PackedFloat32Array()
	var shares := _cumulative_shares()
	# Inverse-CDF sampling of a bounded power law between the sizes; exponent 1 is the log-uniform limit.
	var power := 1.0 - size_exponent
	var log_uniform := absf(power) < 1e-6
	var low := log(size_low) if log_uniform else pow(size_low, power)
	var high := log(size_high) if log_uniform else pow(size_high, power)
	var buffers: Dictionary[Vector3i, PackedFloat32Array] = {}  # (cell x, cell z, class, kind, variant packed)
	var counts := {"large": 0, "medium": 0, "small": 0}
	var kind_counts := PackedInt32Array()
	kind_counts.resize(Kind.size())
	var hidden := 0
	var loose_large: Array = []  # [mesh index, Transform3D] of large fragments on the floor outside the pile
	var half := footprint * 0.5
	var drifts := FastNoiseLite.new()
	drifts.seed = seed
	drifts.frequency = 0.45  # per meter: drifts about a metre or two across
	drifts.fractal_octaves = 3
	var thinned := 0
	for i in count:
		var loose := rng.randf() < spill
		var angle := rng.randf() * TAU
		# Uniform over the ellipse (sqrt for area); loose pieces land in a ring just outside it.
		var radius := sqrt(rng.randf()) if not loose else rng.randf_range(1.0, 1.35)
		var x := cos(angle) * radius * half.x
		var z := sin(angle) * radius * half.y
		if rectangular:
			x = rng.randf_range(-half.x, half.x)
			z = rng.randf_range(-half.y, half.y)
		elif banked:
			z = absf(sin(angle)) * radius * footprint.y - half.y
		var pick := low + rng.randf() * (high - low)
		var size := exp(pick) if log_uniform else pow(pick, 1.0 / power)
		var surface := _surface_with_noise(x, z, shape_noise)
		var y := rng.randf() * surface
		var drift := drifts.get_noise_2d(x, z) * 0.5 + 0.5
		if rng.randf() > smoothstep(patchiness - 0.3, patchiness + 0.15, drift) and patchiness > 0.0:
			thinned += 1
			continue
		var ground := 0.0
		if bank != null:
			var on_bank: Vector3 = bank.global_transform.affine_inverse() * (global_transform * Vector3(x, 0.0, z)) \
					if is_inside_tree() else Vector3(x, 0.0, z)
			var cover: float = bank.call(&"cover_at", on_bank.x, on_bank.z)
			if rng.randf() > lerpf(open_share, 1.0, smoothstep(-0.35, 0.35, cover)):
				thinned += 1
				continue
			ground = maxf(0.0, bank.call(&"height_at", on_bank.x, on_bank.z))
		if surface - y > size:
			hidden += 1
			continue
		var kind := 0 if size >= large_size else (2 if size < small_size else 1)
		counts[CLASSES[kind]] += 1
		var stock := _pick_kind(shares, rng.randf())
		kind_counts[stock] += 1
		var extent := _extent(stock, size, rng)
		if stock == Kind.CONCRETE and scanned_lumps:  # scans keep their proportions, nearly
			extent = Vector3(size, size * rng.randf_range(0.8, 1.0), size * rng.randf_range(0.85, 1.0))
		# At rest: on its broad side (its thin axis is local Y), turned at random, tilted with the heap's slope and a
		# little more. Lumps tilt further and may lie either way up; some bricks lie on edge. Random orientations
		# (the old fields) stood thin pieces on end, which read as a pile of confetti.
		var mesh_index := _pick_piece(stock, size, rng)
		var piece: Dictionary = _pieces[mesh_index - KINDS * VARIANTS] if mesh_index >= 0 else {}
		if not piece.is_empty():
			extent = _piece_scale(piece, size, rng) * piece["box"]
		var basis := Basis.from_euler(Vector3(0.0, rng.randf() * TAU, 0.0))
		var lean := 0.4 if stock == Kind.CONCRETE else (0.15 if stock == Kind.TIMBER else 0.3)
		var tilt := Vector3(rng.randf_range(-lean, lean), 0.0, rng.randf_range(-lean, lean))
		if stock == Kind.CONCRETE and rng.randf() < 0.5:
			tilt.x += PI
		elif stock == Kind.BRICK and rng.randf() < 0.25:
			tilt.x += PI * 0.5
		elif stock == Kind.TIMBER and extent.z < 0.3 * extent.x and rng.randf() < 0.3:  # lumber on edge, not on end
			basis = basis * Basis(Vector3.RIGHT, PI * 0.5)
		elif not piece.is_empty() and rng.randf() < piece["face_down"]:
			tilt.x += PI
		var slope := _slope_with_noise(Vector2(x, z), shape_noise)
		basis = Basis(Quaternion(Vector3.UP, Vector3(-slope.x, 1.0, -slope.y).normalized())) \
				* Basis.from_euler(tilt) * basis
		basis = basis.scaled_local(extent / _box_of(mesh_index))
		if banked:  # nothing sticks into the wall
			var out := basis.scaled_local(_box_of(mesh_index))
			z = maxf(z, 0.5 * (absf(out.x.z) + absf(out.y.z) + absf(out.z.z)) - half.y)
		var lift := extent.y * 0.5
		# Pieces on soil lie a little sunk in it.
		var above := lift - (minf(extent.y * 0.35, 0.03) if ground > 0.004 else 0.0)
		var origin := Vector3(x, y + ground + above, z)
		if contact_min_size > 0.0 and size >= contact_min_size and surface < 0.03:
			# A thin wide slab shades only a rim round itself.
			var blot := maxf(extent.x, extent.z) * 1.7 if piece.is_empty() else maxf(extent.x, extent.z) * 1.1 + 0.08
			contacts.append_array(PackedFloat32Array([
				blot * cos(angle), 0.0, blot * sin(angle), x,
				0.0, 1.0, 0.0, y + ground + 0.004,
				-blot * sin(angle), 0.0, blot * cos(angle), z,
				1.0, 1.0, 1.0, clampf(extent.y / 0.03, 0.35, 1.0) * (1.0 if piece.is_empty() else 0.5)]))
		var variant := rng.randi() % VARIANTS
		if mesh_index < 0:
			mesh_index = stock * VARIANTS + variant
		var key := Vector3i(roundi(x / cell), roundi(z / cell), kind * shapes + mesh_index)
		if kind == 0 and loose:
			loose_large.append([mesh_index, Transform3D(basis, origin)])
		if not buffers.has(key):
			buffers[key] = PackedFloat32Array()
		var finish := _finish(stock, rng)
		if piece.get("plain", false):  # unpainted, or painted another colour than the walls
			finish = Color(0.86, 0.85, 0.82) * rng.randf_range(0.88, 1.0)
		elif piece.get("painted", 0.0) > 0.0 and rng.randf() < piece["painted"] and not paint_colors.is_empty():
			finish = paint_colors[rng.randi() % paint_colors.size()] * rng.randf_range(0.8, 1.0)
		buffers[key].append_array(PackedFloat32Array([
			basis.x.x, basis.y.x, basis.z.x, origin.x,
			basis.x.y, basis.y.y, basis.z.y, origin.y,
			basis.x.z, basis.y.z, basis.z.z, origin.z,
			finish.r, finish.g, finish.b, 1.0,
			# Custom data: kind (of a scanned piece: its shape), a per-piece random, how deep under the heap's
			# surface it lies and how high its middle is above the ground (m).
			float(stock if piece.is_empty() else piece["shape"]), rng.randf(), maxf(0.0, surface - y), above,
		]))
	var covered: Dictionary[Vector3i, int] = {}
	if skip_covered and peak_height > 0.1:
		covered = _drop_covered(buffers)
	var fill: HeapFill = null
	if peak_height >= 0.1 and not _pieces.is_empty():
		fill = HeapFill.new(footprint, _surface_with_noise.bind(shape_noise))
		if bank == null:
			fill.settle(buffers, _box_of_key)
		else:  # a bank holds its pieces up
			fill.add(buffers, _box_of_key)
	for key: Vector3i in covered:
		var dropped: int = covered[key]
		hidden += dropped
		@warning_ignore("integer_division")
		counts[CLASSES[key.z / shapes]] -= dropped
		@warning_ignore("integer_division")
		kind_counts[_kind_of(key.z % shapes)] -= dropped
	var litter := _strew_litter(buffers, fill, rng) if fill != null and bank == null else 0
	return {
		"count": count, "litter": litter, "buffers": buffers, "counts": counts, "kind_counts": kind_counts, "hidden": hidden,
		"thinned": thinned, "contacts": contacts, "loose_large": loose_large, "fill": fill,
	}


## Whether the heap has a body of dust and grit under its pieces, and a distant version.
func _has_body() -> bool:
	return far_range > 0.0 and peak_height >= 0.1


## Lays the litter on the heap and round it. Returns how many handfuls. They are small pieces, and the rags medium ones.
func _strew_litter(buffers: Dictionary[Vector3i, PackedFloat32Array], fill: HeapFill, rng: RandomNumberGenerator) -> int:
	var handfuls: Array[int] = []
	var large: Array[int] = []
	for i in _pieces.size():
		if _pieces[i]["kind"] == Kind.LITTER:
			(large if _pieces[i]["clump"] else handfuls).append(i)
	if handfuls.is_empty():
		return 0
	var half := footprint * 0.5 * LITTER_REACH
	var share := float(OS.get_environment("AAA_RUBBLE_SCALE")) if OS.has_environment("AAA_RUBBLE_SCALE") else 1.0
	var wanted := roundi(litter_density * PI * half.x * half.y * clampf(share, 0.0, 1.0))
	var strewn := 0
	for i in wanted:
		var picked := handfuls[rng.randi() % handfuls.size()]
		if not large.is_empty() and rng.randf() < float(_pieces[large[0]]["clump_share"]):
			picked = large[rng.randi() % large.size()]
		var piece := _pieces[picked]
		var stretch: Vector2 = piece["stretch"]
		var scale := rng.randf_range(stretch.x, stretch.y)
		var box: Vector3 = piece["box"] * scale
		var yaw := rng.randf() * TAU
		var place := []
		var reach := 0.35 * maxf(box.x, box.z)
		for attempt in LITTER_TRIES * (5 if piece["clump"] else 1):  # the flattest of a few places: nothing bridges a gap
			var angle := rng.randf() * TAU
			var radius := sqrt(rng.randf())
			var other := fill.rest_at(cos(angle) * radius * half.x, sin(angle) * radius * half.y, reach, _has_body())
			if place.is_empty() or other[2] < place[2]:
				place = other
		var up: Vector3 = place[1]
		var at: Vector3 = place[0]
		if up.y < 0.6 or place[2] > maxf(LITTER_GAP, 0.6 * reach) or (banked and at.z < 0.5 * box.length() - 0.5 * footprint.y):
			continue
		var basis := Basis(Quaternion(Vector3.UP, up)) * Basis.from_euler(Vector3(0.0, yaw, 0.0)) * Basis.from_scale(Vector3.ONE * scale)
		at += up * 0.35 * box.y  # a little sunk in
		var color := Color.WHITE if cloth_colors.is_empty() else cloth_colors[rng.randi() % cloth_colors.size()]
		color *= rng.randf_range(0.8, 1.1)
		var key := Vector3i(0, 0, (1 if piece["clump"] else 2) * _shape_count() + KINDS * VARIANTS + picked)
		if cell_size > 0.0:
			key.x = roundi(at.x / maxf(cell_size, 0.1))
			key.y = roundi(at.z / maxf(cell_size, 0.1))
		if not buffers.has(key):
			buffers[key] = PackedFloat32Array()
		buffers[key].append_array(PackedFloat32Array([
			basis.x.x, basis.y.x, basis.z.x, at.x, basis.x.y, basis.y.y, basis.z.y, at.y, basis.x.z, basis.y.z, basis.z.z, at.z,
			color.r, color.g, color.b, 1.0, float(piece["shape"]), rng.randf(), 0.0, 0.05]))
		strewn += 1
	return strewn


## Rebuilds the fragments from the settings. Returns the stats also kept in `stats`.
func generate() -> Dictionary:
	var started := Time.get_ticks_usec()
	for child in get_children():
		if child.has_meta(&"aaa_rubble"):
			remove_child(child)
			child.queue_free()
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	var meshes := _fragment_meshes(rng)  # KINDS * VARIANTS, kind-major, then the pieces of `piece_sets`
	var fill := wetted(material if material != null else _kit_material(), wetness)
	var coarse: Dictionary[Vector2i, Mesh] = {}  # (class, mesh index): the shape in less detail
	var scan_fills := _use_scans(meshes, coarse)  # mesh index: its material
	var scanned_lumps := scan_fills.size()
	_pieces = _gather_pieces()
	for i in _pieces.size():
		scan_fills[_batch_of(i)] = _pieces[i]["set"].fill()
	for index in scan_fills:
		scan_fills[index] = wetted(scan_fills[index], wetness)
	_shape_noise = _heap_noise()
	var heap := _scatter(rng, _shape_noise, get_node_or_null(soil) if not soil.is_empty() else null, scanned_lumps > 0)
	var buffers: Dictionary[Vector3i, PackedFloat32Array] = heap["buffers"]
	var counts: Dictionary = heap["counts"]
	var kind_counts: PackedInt32Array = heap["kind_counts"]
	var contacts: PackedFloat32Array = heap["contacts"]
	var far := _body_mesh(buffers, heap["fill"]) if _has_body() else null
	var far_triangles := 0
	if far != null:
		add_child(_body_node(far))
		@warning_ignore("integer_division")
		far_triangles = _triangles(far) + _add_far_pieces(buffers, meshes, coarse, scan_fills, fill)
	var batches: Dictionary[int, PackedInt32Array] = {}
	buffers = _batched(buffers, batches)
	_add_shades(_shades(buffers))
	if cell_size <= 0.0:
		var each: Dictionary[int, int] = {}
		for key in buffers:
			each[key.z] = _batch_share(key.z, batches[key.z]) if batches.has(key.z) \
					else _triangles(_mesh_of(key.z, batches, meshes, coarse))
		buffers = _split(buffers, each)
	var instances := 0
	var triangles := 0
	var keys := buffers.keys()
	keys.sort()
	var fingerprint := 0
	for key: Vector3i in keys:
		instances += 1
		fingerprint = hash([fingerprint, key, hash(buffers[key])])
		var piece: int = key.z % _shape_count()
		var mesh := _mesh_of(key.z, batches, meshes, coarse)
		@warning_ignore("integer_division")
		triangles += _triangles(mesh) * (buffers[key].size() / 20)
		var node := _ranged_cell(key, buffers[key], mesh, scan_fills.get(piece, fill))
		if far != null and (node.visibility_range_end <= 0.0 or node.visibility_range_end > far_range):
			fade_out(node, far_range)
		add_child(node)
	if not contacts.is_empty():
		add_child(_contact_blots(contacts))
	if dust_bed:
		add_child(_dust_bed())
	var collision := {"surface_triangles": 0, "hulls": 0}
	if peak_height >= collision_min_height:
		collision = _collision(meshes, heap["loose_large"])
	stats = {
		"requested": heap["count"],
		"fingerprint": str(fingerprint),
		"drawn": counts["large"] + counts["medium"] + counts["small"],
		"hidden": heap["hidden"],
		"thinned": heap["thinned"],
		"large": counts["large"],
		"medium": counts["medium"],
		"small": counts["small"],
		"multimeshes": instances,
		"triangles": triangles,
		"far_triangles": far_triangles,
		"litter": heap["litter"],
		"contacts": contacts.size() / 16,
		"scans": scanned_lumps,
		"pieces": _pieces.size(),
		"kinds": {
			"concrete": kind_counts[Kind.CONCRETE], "plaster": kind_counts[Kind.PLASTER],
			"tile": kind_counts[Kind.TILE], "brick": kind_counts[Kind.BRICK], "timber": kind_counts[Kind.TIMBER],
			"roof_tile": kind_counts[Kind.ROOF_TILE],
			"shingle": kind_counts[Kind.SHINGLE],
		},
		"collision_triangles": collision["surface_triangles"],
		"collision_hulls": collision["hulls"],
		"seconds": (Time.get_ticks_usec() - started) / 1000000.0,
	}
	return stats


## Half the size of the box round an instance (20 floats from `at`) of a shape that fills `box`, along X, Y and Z.
static func _reach(buffer: PackedFloat32Array, at: int, box := Vector3.ONE) -> Vector3:
	return 0.5 * Vector3(
			absf(buffer[at]) * box.x + absf(buffer[at + 1]) * box.y + absf(buffer[at + 2]) * box.z,
			absf(buffer[at + 4]) * box.x + absf(buffer[at + 5]) * box.y + absf(buffer[at + 6]) * box.z,
			absf(buffer[at + 8]) * box.x + absf(buffer[at + 9]) * box.y + absf(buffer[at + 10]) * box.z)


## `_cell`, seen as far as its size allows: ranges are measured from a cell's middle, and a wide cell keeps its pieces as
## long as the narrow ones did.
func _ranged_cell(key: Vector3i, buffer: PackedFloat32Array, mesh: Mesh, fill: Material) -> MultiMeshInstance3D:
	var node := _cell(key, buffer, mesh, fill)
	if cell_size <= 0.0 and node.visibility_range_end > 0.0:
		var size := _span(buffer).size
		node.visibility_range_end += maxf(0.0, 0.5 * (maxf(size.x, size.y) - CELL_NARROWEST))
	return node


## The rectangle the middles of a buffer's pieces lie in (X and Z).
static func _span(buffer: PackedFloat32Array) -> Rect2:
	var span := Rect2(buffer[3], buffer[11], 0.0, 0.0)
	for at in range(20, buffer.size(), 20):
		span = span.expand(Vector2(buffer[at + 3], buffer[at + 11]))
	return span


## Cells sized by what is in them: each buffer is halved across its longer side as CELL_TRIANGLES, CELL_WIDEST and
## CELL_NARROWEST say (`triangles`: of one piece, by the key's Z). Keys keep their class, kind and shape; X counts the
## cells. Every piece stays as it was.
@warning_ignore("integer_division")
func _split(buffers: Dictionary[Vector3i, PackedFloat32Array],
		triangles: Dictionary[int, int]) -> Dictionary[Vector3i, PackedFloat32Array]:
	var cells: Dictionary[Vector3i, PackedFloat32Array] = {}
	for key in buffers:
		var each := triangles[key.z]
		var index := 0
		var waiting: Array[PackedFloat32Array] = [buffers[key]]
		while not waiting.is_empty():
			var buffer: PackedFloat32Array = waiting.pop_back()
			var span := _span(buffer)
			var axis := span.size.max_axis_index()
			var heavy := buffer.size() / 20 * each > CELL_TRIANGLES and span.size[axis] >= 2.0 * CELL_NARROWEST
			if not heavy and span.size[axis] <= CELL_WIDEST:
				cells[Vector3i(index, 0, key.z)] = buffer
				index += 1
				continue
			var middle := span.get_center()[axis]
			var low := PackedFloat32Array()
			var high := PackedFloat32Array()
			for at in range(0, buffer.size(), 20):
				(low if buffer[at + (3 if axis == 0 else 11)] < middle else high).append_array(buffer.slice(at, at + 20))
			waiting.append(high)
			waiting.append(low)
	return cells


## Removes the pieces nobody can see from `buffers`: those whose top lies COVER_MARGIN or more below the middles of other
## pieces everywhere over their extent. A heap is filled through its depth, so this is most of it. Returns how many went
## from each buffer.
func _drop_covered(buffers: Dictionary[Vector3i, PackedFloat32Array]) -> Dictionary[Vector3i, int]:
	var half := footprint * 0.75
	var columns := ceili(2.0 * half.x / COVER_CELL)
	var rows := ceili(2.0 * half.y / COVER_CELL)
	var cover := PackedFloat32Array()
	cover.resize(columns * rows)
	cover.fill(-INF)
	for key in buffers:
		var buffer := buffers[key]
		var box := _box_of(key.z % _shape_count())
		for at in range(0, buffer.size(), 20):
			# A piece covers the middle of its extent (its rim is broken), up to its own middle.
			var reach := _reach(buffer, at, box) * COVER_SHARE
			var height := buffer[at + 7]
			for row in range(maxi(0, ceili((buffer[at + 11] - reach.z + half.y) / COVER_CELL)),
					mini(rows, floori((buffer[at + 11] + reach.z + half.y) / COVER_CELL))):
				for column in range(maxi(0, ceili((buffer[at + 3] - reach.x + half.x) / COVER_CELL)),
						mini(columns, floori((buffer[at + 3] + reach.x + half.x) / COVER_CELL))):
					var index := row * columns + column
					cover[index] = maxf(cover[index], height)
	var dropped: Dictionary[Vector3i, int] = {}
	for key: Vector3i in buffers.keys():
		var buffer := buffers[key]
		var box := _box_of(key.z % _shape_count())
		var kept := PackedFloat32Array()
		for at in range(0, buffer.size(), 20):
			var reach := _reach(buffer, at, box)
			var top := buffer[at + 7] + reach.y + COVER_MARGIN
			var first_column := floori((buffer[at + 3] - reach.x + half.x) / COVER_CELL)
			var last_column := floori((buffer[at + 3] + reach.x + half.x) / COVER_CELL)
			var first_row := floori((buffer[at + 11] - reach.z + half.y) / COVER_CELL)
			var last_row := floori((buffer[at + 11] + reach.z + half.y) / COVER_CELL)
			var seen := first_column < 0 or first_row < 0 or last_column >= columns or last_row >= rows
			var row := first_row
			while not seen and row <= last_row:
				for column in range(first_column, last_column + 1):
					if cover[row * columns + column] < top:
						seen = true
						break
				row += 1
			if seen:
				kept.append_array(buffer.slice(at, at + 20))
		@warning_ignore("integer_division")
		var gone := (buffer.size() - kept.size()) / 20
		if gone > 0:
			dropped[key] = gone
			buffers[key] = kept
			if kept.is_empty():
				buffers.erase(key)
	return dropped


## The body of the heap, under its pieces at every distance: it closes the gaps between them near by (no light or sky
## comes through a heap) and stands in for the small ones far off. A grid whose points take the colour of the highest piece near them and lie
## under it, so the biggest pieces stand out of it, in flat facets. With scanned pieces (`fill`) it is the fines they lie in. It covers the footprint, where the heap has height; the
## pieces scattered past that lie on bare floor, and the biggest of them are drawn as pieces. Points with no piece lie on the floor, and cells with none are left out.
func _body_mesh(buffers: Dictionary[Vector3i, PackedFloat32Array], fill: HeapFill) -> ArrayMesh:
	var half := footprint * 0.55
	var fines := fill != null
	var most := FINES_STEPS if fines else FAR_STEPS
	var columns := clampi(ceili(2.0 * half.x / FAR_CELL), 2, most)
	var rows := clampi(ceili(2.0 * half.y / FAR_CELL), 2, most)
	var step := Vector2(2.0 * half.x / columns, 2.0 * half.y / rows)
	var points := PackedVector3Array()
	var colors := PackedColorArray()
	for row in rows + 1:
		for column in columns + 1:
			points.append(Vector3(column * step.x - half.x, 0.0, row * step.y - half.y))
			colors.append(soil_tint())
	if fines:
		fill.fines(points, colors)
		for i in colors.size():
			colors[i] = _fines_tint(colors[i])
		_lift_crumbs(buffers, points, columns, step, half)
	for key in buffers:
		if fines:
			break
		var buffer := buffers[key]
		var box := _box_of(key.z % _shape_count())
		for at in range(0, buffer.size(), 20):
			var column := roundi((buffer[at + 3] + half.x) / step.x)
			var row := roundi((buffer[at + 11] + half.y) / step.y)
			if column < 0 or row < 0 or column > columns or row > rows:
				continue
			var index := row * (columns + 1) + column
			var under := _reach(buffer, at, box).y
			var height := buffer[at + 7] - under - BODY_DEPTH
			if height > points[index].y:
				points[index].y = height
				var piece := Color(buffer[at + 12], buffer[at + 13], buffer[at + 14])
				colors[index] = piece.lerp(soil_tint(), 0.7).darkened(0.65 * buffer[at + 17])  # gaps between pieces are dark
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	tool.set_smooth_group(0 if fines else -1)
	for row in rows:
		for column in columns:
			var a := row * (columns + 1) + column
			var c := a + columns + 1
			if maxf(maxf(points[a].y, points[a + 1].y), maxf(points[c].y, points[c + 1].y)) < 0.02:
				continue
			for corners: Array in [[a, a + 1, c + 1], [a, c + 1, c]]:
				var normal := (points[corners[2]] - points[corners[0]]).cross(points[corners[1]] - points[corners[0]])
				for corner: int in corners:
					if not fines:
						tool.set_normal(normal.normalized())
					tool.set_color(colors[corner])
					tool.add_vertex(points[corner])
	if fines:
		tool.generate_normals()
	return tool.commit()


## What the fines' scan is multiplied by, halved to fit a vertex colour, among pieces of this colour.
static func _fines_tint(piece: Color) -> Color:
	var scan := FINES_COLOR.srgb_to_linear()
	var own := piece.srgb_to_linear()
	var gain := Color.WHITE.lerp(Color(own.r / scan.r, own.g / scan.g, own.b / scan.b), FINES_TINT)
	return (gain * FINES_SHADE * 0.5).clamp().linear_to_srgb()


## Small pieces the fines would bury lie on them instead: the crumbs and chips that litter the surface of real debris.
@warning_ignore("integer_division")
func _lift_crumbs(buffers: Dictionary[Vector3i, PackedFloat32Array], points: PackedVector3Array, columns: int,
		step: Vector2, half: Vector2) -> void:
	for key: Vector3i in buffers.keys():
		if key.z / _shape_count() == 0:
			continue
		var buffer := buffers[key]
		var box := _box_of(key.z % _shape_count())
		for at in range(0, buffer.size(), 20):
			var spot := Vector2((buffer[at + 3] + half.x) / step.x, (buffer[at + 11] + half.y) / step.y)
			var cell := Vector2i(spot.floor())
			if cell.x < 0 or cell.y < 0 or cell.x >= columns or (cell.y + 2) * (columns + 1) > points.size():
				continue
			var a := cell.y * (columns + 1) + cell.x
			var part := spot - spot.floor()
			var height := lerpf(lerpf(points[a].y, points[a + 1].y, part.x),
					lerpf(points[a + columns + 1].y, points[a + columns + 2].y, part.x), part.y)
			var rest := height + 0.4 * _reach(buffer, at, box).y
			if buffer[at + 7] < rest:
				buffer[at + 7] = rest
				buffer[at + 18] = 0.0  # no longer deep in the heap
		buffers[key] = buffer


## The heap's biggest pieces again, in the coarsest shape of each, shown from `far_range` on. Returns their triangles.
@warning_ignore("integer_division")
func _add_far_pieces(buffers: Dictionary[Vector3i, PackedFloat32Array], meshes: Array[Mesh],
		coarse: Dictionary[Vector2i, Mesh], scan_fills: Dictionary[int, Material], fill: Material) -> int:
	var sizes := PackedVector2Array()  # size, index into `places`
	var places: Array[Vector4i] = []  # a buffer's key and where in it
	for key in buffers:
		if key.z / _shape_count() == CLASSES.size() - 1 or _kind_of(key.z % _shape_count()) == Kind.LITTER:
			continue
		for at in range(0, buffers[key].size(), 20):
			if buffers[key][at + 18] > 0.15:  # deep in the heap: it would show as a corner at most
				continue
			var reach := _reach(buffers[key], at, _box_of(key.z % _shape_count()))
			sizes.append(Vector2(-reach.x * reach.z, places.size()))
			places.append(Vector4i(key.x, key.y, key.z, at))
	sizes.sort()
	var last := (CLASSES.size() - 1) * _shape_count()  # the small class has the coarsest shapes
	var chosen: Dictionary[Vector3i, PackedFloat32Array] = {}
	for entry in sizes.slice(0, far_pieces):
		var place := places[int(entry.y)]
		var key := Vector3i(0, 0, last + place.z % _shape_count())
		if not chosen.has(key):
			chosen[key] = PackedFloat32Array()
		chosen[key].append_array(buffers[Vector3i(place.x, place.y, place.z)].slice(place.w, place.w + 20))
	var batches: Dictionary[int, PackedInt32Array] = {}
	chosen = _batched(chosen, batches)
	var triangles := 0
	for key in chosen:
		var piece := key.z - last
		var mesh := _mesh_of(key.z, batches, meshes, coarse)
		var node := _cell(Vector3i(0, 0, piece), chosen[key], mesh, scan_fills.get(piece, fill))
		node.name = "Far_%d" % piece
		node.visibility_range_begin = far_range * (1.0 - FAR_FADE)
		triangles += _triangles(mesh) * (chosen[key].size() / 20)
		add_child(node)
	return triangles


## The dirt the distant mesh is tinted with, matching the film the pieces' shaders give them (sRGB).
static func soil_tint() -> Color:
	return Color(0.39, 0.34, 0.27)


func _body_node(mesh: ArrayMesh) -> MeshInstance3D:
	var skin := StandardMaterial3D.new()
	skin.vertex_color_use_as_albedo = true
	skin.vertex_color_is_srgb = true
	skin.albedo_color = Color.WHITE.darkened(0.75 * wetness)
	skin.roughness = 0.95
	skin.metallic_specular = 0.05  # it lies in the pieces' shade: any sheen shows as flat grey paper between them
	if not _pieces.is_empty():
		skin.albedo_color *= Color(2.0, 2.0, 2.0).linear_to_srgb()
		skin.uv1_triplanar = true
		skin.uv1_world_triplanar = true
		skin.uv1_triplanar_sharpness = 8.0
		skin.uv1_scale = Vector3.ONE / FINES_SIZE
		skin.albedo_texture = load(FINES_ALBEDO)
		skin.normal_enabled = true
		skin.normal_texture = load(FINES_NORMAL)
		skin.normal_scale = 1.6
	elif dust_normal != null:  # grit, like the bed the heap lies on
		skin.uv1_triplanar = true
		skin.uv1_world_triplanar = true
		skin.uv1_scale = Vector3.ONE * 1.5
		skin.normal_enabled = true
		skin.normal_texture = dust_normal
		skin.normal_scale = 1.6
	if dust_orm != null:
		skin.ao_enabled = true
		skin.ao_texture = dust_orm
		skin.ao_light_affect = 0.8
	var node := MeshInstance3D.new()
	node.name = "Body"
	node.set_meta(&"aaa_rubble", true)
	node.mesh = mesh
	node.material_override = skin
	node.layers = DEBRIS_LAYER
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	return node


## The pile's surface height at a point (meters, from its middle): a dome with a wandering outline, humps and hollows.
## Its middle is always `peak_height`; a `banked` pile has it at the middle of the wall's foot.
func surface_at(x: float, z: float) -> float:
	if _shape_noise == null:
		return 0.0
	return _surface_with_noise(x, z, _shape_noise)


func _surface_with_noise(x: float, z: float, shape_noise: FastNoiseLite) -> float:
	var half := footprint * 0.5
	if rectangular:
		return peak_height
	var at := Vector2(x / maxf(half.x, 0.01), z / maxf(half.y, 0.01))
	var humps := at
	if banked:
		at.y = maxf(z + half.y, 0.0) / maxf(footprint.y, 0.01)
		humps = Vector2(x / maxf(footprint.y, 0.01), at.y)  # as long as they are deep, however long the bank
	var radius := at.length()
	if radius >= 1.0:
		return 0.0
	var away := smoothstep(0.0, 0.45, radius) * lumpiness
	var broad := shape_noise.get_noise_2d(humps.x, humps.y) * away
	var lobes := shape_noise.get_noise_2d(humps.x * 0.6 + 40.0, humps.y * 0.6) * away
	var reach := minf(radius * (1.0 + 0.9 * maxf(lobes + 0.15 * away, 0.0)), 1.0)
	return peak_height * pow(1.0 - reach * reach, 1.5) * (1.0 + 1.1 * broad)


## The heap's slope (dy/dx, dy/dz) at a point.
func _slope_with_noise(at: Vector2, shape_noise: FastNoiseLite) -> Vector2:
	const STEP := 0.05
	return Vector2(_surface_with_noise(at.x + STEP, at.y, shape_noise) - _surface_with_noise(at.x - STEP, at.y, shape_noise),
			_surface_with_noise(at.x, at.y + STEP, shape_noise) - _surface_with_noise(at.x, at.y - STEP, shape_noise)) / (2.0 * STEP)


func _heap_noise() -> FastNoiseLite:
	var noise := FastNoiseLite.new()
	noise.seed = seed + 5
	noise.frequency = 1.1  # over a normalized heap: a handful of humps
	noise.fractal_octaves = 3
	return noise


func _collision_surface_faces(shape_noise: FastNoiseLite) -> PackedVector3Array:
	var half := footprint * 0.5
	var point := func(ring: int, segment: int) -> Vector3:
		var radius := float(ring) / SURFACE_RINGS
		var angle := (PI if banked else TAU) * segment / SURFACE_SEGMENTS
		var x := cos(angle) * radius * half.x
		var z := sin(angle) * radius * half.y if not banked else sin(angle) * radius * footprint.y - half.y
		return Vector3(x, _surface_with_noise(x, z, shape_noise), z)
	var faces := PackedVector3Array()
	for ring in SURFACE_RINGS:
		for segment in SURFACE_SEGMENTS:
			var a: Vector3 = point.call(ring, segment)
			var b: Vector3 = point.call(ring, segment + 1)
			var c: Vector3 = point.call(ring + 1, segment + 1)
			var d: Vector3 = point.call(ring + 1, segment)
			# Godot's front faces are clockwise from above; ring 0's a and b are both the middle, so its fan is a, d, c.
			faces.append_array([a, d, c] if ring == 0 else [a, c, b, a, d, c])
	return faces


## One static body: the pile's surface as a triangle mesh over its ellipse, and a convex hull per loose large
## fragment (its own mesh, transformed, so it matches what is drawn). Returns the counts for the stats.
@warning_ignore("integer_division")
func _collision(meshes: Array[Mesh], loose_large: Array) -> Dictionary:
	var body := StaticBody3D.new()
	body.name = "Collision"
	body.set_meta(&"aaa_rubble", true)
	body.set_meta(&"aaa_surface", surface)
	body.add_to_group(&"aaa_no_reference")  # the Blender reference export would turn the trimesh into a mesh
	var faces := _collision_surface_faces(_shape_noise)
	var surface := ConcavePolygonShape3D.new()
	surface.set_faces(faces)
	var shape := CollisionShape3D.new()
	shape.name = "Surface"
	shape.shape = surface
	body.add_child(shape)
	for entry: Array in loose_large:
		var at: Transform3D = entry[1]
		var hull := ConvexPolygonShape3D.new()
		var points: PackedVector3Array = _pieces[entry[0] - KINDS * VARIANTS]["hull"] if entry[0] >= KINDS * VARIANTS \
				else meshes[entry[0]].get_faces()
		hull.points = at * points
		var piece := CollisionShape3D.new()
		piece.name = "Piece%d" % body.get_child_count()
		piece.shape = hull
		body.add_child(piece)
	add_child(body)
	return {"surface_triangles": faces.size() / 3, "hulls": loose_large.size()}


func aaa_get_state() -> Dictionary:
	return {"rubble": {String(name): stats}}


@warning_ignore("integer_division")
func _cell(key: Vector3i, buffer: PackedFloat32Array, mesh: Mesh, fill: Material) -> MultiMeshInstance3D:
	var kind: int = key.z / _shape_count()
	var piece: int = key.z % _shape_count()
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_colors = true
	multimesh.use_custom_data = true
	multimesh.mesh = mesh
	multimesh.instance_count = buffer.size() / 20  # 12 transform + 4 color + 4 custom floats each
	multimesh.buffer = buffer
	var node := MultiMeshInstance3D.new()
	node.name = "%s_%s_%d_%d_%d" % [CLASSES[kind], Kind.keys()[_kind_of(piece)].to_lower(), key.x, key.y,
			piece % VARIANTS if piece < KINDS * VARIANTS else piece]
	node.set_meta(&"aaa_rubble", true)
	node.multimesh = multimesh
	node.layers = DEBRIS_LAYER if kind < 2 else CRUMB_LAYER
	node.material_override = fill
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	node.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if kind == 0 and piece < KINDS * VARIANTS  # or _shades
			else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
	if kind > 0:
		node.visibility_range_end = medium_range if kind == 1 else small_range
		node.visibility_range_end_margin = node.visibility_range_end * 0.15
		node.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
	return node


## The fragment meshes, KINDS x VARIANTS, kind-major. Each is a unit box ([-0.5, 0.5] on every axis; instances
## scale it to the piece's size) cut by random fracture planes: a convex piece whose faces carry a tag in UV.x
## (BROKEN, FRONT, BACK, SIDE) for the material.
static func _fragment_face_sets(rng: RandomNumberGenerator) -> Array:
	var sets: Array = []
	for stock in KINDS:
		for variant in VARIANTS:
			var faces := _box_faces(stock)
			var cuts: Array[Plane] = []
			match stock:
				Kind.CONCRETE:  # a lump: many cuts all round
					for i in 7:
						cuts.append(Plane(_random_direction(rng), rng.randf_range(0.22, 0.4)))
				Kind.PLASTER, Kind.TILE:  # a flat piece: cuts square to the face, spread round it
					# Cut directions are spread evenly (a quarter turn apart, jittered) and none goes deeper than
					# 0.15 from the middle, so the piece stays a chunky polygon; two deep cuts from opposite sides
					# made needles that read as bristles on the heap.
					var turn := rng.randf() * TAU
					for i in (5 if stock == Kind.PLASTER else 4):
						var angle := turn + TAU * i / (5.0 if stock == Kind.PLASTER else 4.0) + rng.randf_range(-0.4, 0.4)
						var normal := Vector3(cos(angle), rng.randf_range(-0.25, 0.25), sin(angle)).normalized()
						cuts.append(Plane(normal, rng.randf_range(0.15, 0.42)))
				Kind.BRICK:  # a broken end and chipped corners
					cuts.append(Plane(Vector3(1.0, rng.randf_range(-0.3, 0.3), rng.randf_range(-0.3, 0.3)).normalized(),
							rng.randf_range(-0.05, 0.4)))
					for i in 2:
						cuts.append(Plane(_random_direction(rng), rng.randf_range(0.4, 0.47)))
			for plane in cuts:
				faces = clip_faces(faces, plane)
			sets.append(faces)
	return sets


static func _fragment_meshes(rng: RandomNumberGenerator) -> Array[Mesh]:
	var meshes: Array[Mesh] = []
	for faces: Array in _fragment_face_sets(rng):
		meshes.append(_mesh_from_faces(faces))
	return meshes


## A unit box's faces as [points, tag]: the finished front is +Y. Plaster's sides are breaks (a slab torn from a
## wall); a tile keeps its factory edges and a brick its skin all round.
static func _box_faces(stock: int) -> Array:
	var side := BROKEN if stock == Kind.PLASTER else SIDE
	var front := FRONT if stock != Kind.CONCRETE else SIDE
	var back := BACK if stock != Kind.CONCRETE else SIDE
	var h := 0.5
	return [
		[PackedVector3Array([Vector3(-h, h, -h), Vector3(h, h, -h), Vector3(h, h, h), Vector3(-h, h, h)]), front],
		[PackedVector3Array([Vector3(-h, -h, -h), Vector3(-h, -h, h), Vector3(h, -h, h), Vector3(h, -h, -h)]), back],
		[PackedVector3Array([Vector3(h, -h, -h), Vector3(h, -h, h), Vector3(h, h, h), Vector3(h, h, -h)]), side],
		[PackedVector3Array([Vector3(-h, -h, -h), Vector3(-h, h, -h), Vector3(-h, h, h), Vector3(-h, -h, h)]), side],
		[PackedVector3Array([Vector3(-h, -h, h), Vector3(-h, h, h), Vector3(h, h, h), Vector3(h, -h, h)]), side],
		[PackedVector3Array([Vector3(-h, -h, -h), Vector3(h, -h, -h), Vector3(h, h, -h), Vector3(-h, h, -h)]), side],
	]


## Cuts a convex polytope (faces as [points, tag]) with a plane, keeping the side behind it, and closes the cut with
## a BROKEN face. A plane that misses the polytope leaves it as it was.
static func clip_faces(faces: Array, plane: Plane) -> Array:
	var kept: Array = []
	var cut := PackedVector3Array()
	for face: Array in faces:
		var points: PackedVector3Array = face[0]
		var out := PackedVector3Array()
		for i in points.size():
			var a := points[i]
			var b := points[(i + 1) % points.size()]
			var da := plane.distance_to(a)
			var db := plane.distance_to(b)
			if da <= 0.0:
				out.append(a)
			if (da < 0.0 and db > 0.0) or (da > 0.0 and db < 0.0):
				var p := a + (b - a) * (da / (da - db))
				out.append(p)
				cut.append(p)
		if out.size() >= 3:
			kept.append([out, face[1]])
	if kept.is_empty():
		return faces  # the plane would remove everything: keep the piece whole
	var ring := _ring(cut, plane.normal)
	if ring.size() >= 3:
		kept.append([ring, BROKEN])
	return kept


## Distinct points of a planar cut ordered around their middle.
static func _ring(points: PackedVector3Array, normal: Vector3) -> PackedVector3Array:
	var unique := PackedVector3Array()
	for p in points:
		var seen := false
		for q in unique:
			if p.distance_squared_to(q) < 1e-10:
				seen = true
				break
		if not seen:
			unique.append(p)
	if unique.size() < 3:
		return unique
	var middle := Vector3.ZERO
	for p in unique:
		middle += p
	middle /= unique.size()
	var u := normal.cross(Vector3.UP if absf(normal.y) < 0.9 else Vector3.RIGHT).normalized()
	var v := normal.cross(u)
	var angles: Array = []
	for p in unique:
		angles.append([atan2((p - middle).dot(v), (p - middle).dot(u)), p])
	angles.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
	var ring := PackedVector3Array()
	for entry: Array in angles:
		ring.append(entry[1])
	return ring


static func _mesh_from_faces(faces: Array) -> Mesh:
	var middle := Vector3.ZERO
	var total := 0
	for face: Array in faces:
		for p: Vector3 in face[0]:
			middle += p
			total += 1
	middle /= maxi(total, 1)
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for face: Array in faces:
		var points: PackedVector3Array = face[0]
		for k in range(1, points.size() - 1):  # a fan over each convex face
			var a := points[0]
			var b := points[k]
			var c := points[k + 1]
			if (b - a).cross(c - a).length_squared() < 1e-14:
				continue
			# Godot draws clockwise triangles as front faces: wind each one clockwise seen from outside.
			if (b - a).cross(c - a).dot((a + b + c) / 3.0 - middle) > 0.0:
				var swap := b
				b = c
				c = swap
			var outward := (c - a).cross(b - a).normalized()
			for corner in [a, b, c]:
				tool.set_normal(outward)
				tool.set_uv(Vector2(float(face[1]), 0.0))
				tool.add_vertex(corner)
	return tool.commit()


static func _random_direction(rng: RandomNumberGenerator) -> Vector3:
	var z := rng.randf_range(-1.0, 1.0)
	var angle := rng.randf() * TAU
	var r := sqrt(1.0 - z * z)
	return Vector3(r * cos(angle), z, r * sin(angle))


## The piece's real size in meters (the unit mesh is scaled by it).
func _extent(stock: int, size: float, rng: RandomNumberGenerator) -> Vector3:
	match stock:
		Kind.PLASTER:
			# Crumbs are flakes: never thicker than a third of their width, or they stand like pegs.
			return Vector3(size, minf(rng.randf_range(0.012, 0.028), size * 0.35), size * rng.randf_range(0.6, 1.0))
		Kind.TILE:
			var across := minf(size, TILE_SIZE) * rng.randf_range(0.7, 1.0)
			return Vector3(across, minf(TILE_THICKNESS, across * 0.35), across * rng.randf_range(0.7, 1.0))
		Kind.BRICK:  # whole and half bricks in a heap; crumbs of brick among small litter
			var share := clampf(size / BRICK_SIZE.x, 0.08, 1.0)
			if size >= 0.1:
				share = maxf(share, 0.6)
			return BRICK_SIZE * share * rng.randf_range(0.96, 1.04)
	return Vector3(size * rng.randf_range(0.7, 1.3), size * rng.randf_range(0.4, 0.9) * thickness / 0.65,
			size * rng.randf_range(0.7, 1.3))


func _finish(stock: int, rng: RandomNumberGenerator) -> Color:
	match stock:
		Kind.PLASTER, Kind.TIMBER:
			return paint_colors[rng.randi() % paint_colors.size()] if not paint_colors.is_empty() else Color(0.85, 0.82, 0.74)
		Kind.TILE:
			return glaze_colors[rng.randi() % glaze_colors.size()] if not glaze_colors.is_empty() else Color(0.8, 0.82, 0.8)
		Kind.BRICK:
			return brick_color * rng.randf_range(0.8, 1.15)
		Kind.ROOF_TILE:
			return roof_tile_color * rng.randf_range(0.8, 1.12)
		Kind.SHINGLE:
			return shingle_color * rng.randf_range(0.85, 1.1)
	return concrete_color * rng.randf_range(0.85, 1.08)


func _cumulative_shares() -> PackedFloat32Array:
	var shares := PackedFloat32Array()
	var total := 0.0
	for k in Kind.size():
		var made := k < KINDS or _pieces.any(func(piece: Dictionary) -> bool: return piece["kind"] == k)
		shares.append(maxf(kind_shares[k], 0.0) if k < kind_shares.size() and made else 0.0)
		total += shares[k]
	var out := PackedFloat32Array()
	var running := 0.0
	for k in Kind.size():
		running += shares[k] / total if total > 0.0 else (1.0 / KINDS if k < KINDS else 0.0)
		out.append(running)
	return out


static func _pick_kind(cumulative: PackedFloat32Array, roll: float) -> int:
	for k in cumulative.size():
		if roll < cumulative[k]:
			return k
	return cumulative.find(cumulative[-1])  # rounding left the sum under the roll: the last kind with a share


func _gather_pieces() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for pieces in piece_sets:
		if pieces != null:
			for piece: Dictionary in pieces.pieces():
				out.append(piece.merged({"set": pieces}))  # not in the set's own: it would hold itself and never be freed
	return out


func _shape_count() -> int:
	return KINDS * VARIANTS + _pieces.size()


@warning_ignore("integer_division")
func _kind_of(shape: int) -> int:
	return shape / VARIANTS if shape < KINDS * VARIANTS else _pieces[shape - KINDS * VARIANTS]["kind"]


## What a shape's mesh fills before it is scaled: the kit's are unit boxes, scanned pieces are in meters.
func _box_of(shape: int) -> Vector3:
	return Vector3.ONE if shape < KINDS * VARIANTS else _pieces[shape - KINDS * VARIANTS]["box"]


func _box_of_key(key: Vector3i) -> Vector3:
	return _box_of(key.z % _shape_count())


## The shape number of a scanned piece of this kind about `size` long, or -1 where no set has the kind. Sizes no piece
## comes near go to the crumbs (smaller) or to the largest pieces.
func _pick_piece(stock: int, size: float, rng: RandomNumberGenerator) -> int:
	if _pieces.is_empty():
		return -1
	var near := PackedInt32Array()
	var crumbs := PackedInt32Array()
	var largest := PackedInt32Array()
	var loose := PackedInt32Array()
	var longest := 0.0
	for i in _pieces.size():
		if _pieces[i]["kind"] == stock:
			longest = maxf(longest, _pieces[i]["length"])
	for i in _pieces.size():
		if _pieces[i]["kind"] != stock:
			continue
		var length: float = _pieces[i]["length"]
		if maxf(size / length, length / size) < PIECE_FIT:
			near.append(i)
		if _pieces[i]["crumb"]:
			crumbs.append(i)
		if length > longest / PIECE_FIT:
			largest.append(i)
		if not _pieces[i]["clump"] and not _pieces[i]["crumb"]:
			loose.append(i)
	if near.is_empty():
		near = largest if size > longest or crumbs.is_empty() else crumbs
	if near.is_empty():
		return -1
	var picked := near[rng.randi() % near.size()]
	if _pieces[picked]["clump"] and not loose.is_empty() and rng.randf() > _pieces[picked]["clump_share"]:
		picked = loose[rng.randi() % loose.size()]
	return KINDS * VARIANTS + picked


## Scaled towards `size` as far as its set lets it (a brick is a brick); crumbs shrink to any size. A slab made longer
## gets no thicker than a fifth.
static func _piece_scale(piece: Dictionary, size: float, rng: RandomNumberGenerator) -> Vector3:
	var limits: Vector2 = piece["stretch"]
	var low := 0.0 if piece["crumb"] else limits.x
	var scale := clampf(size / piece["length"], low, limits.y) * rng.randf_range(0.97, 1.03)
	if piece["lengthwise"] and not piece["crumb"]:
		return Vector3(scale, 1.0, 1.0)
	return Vector3(scale, minf(scale, 1.2), scale)


## The shape a piece's batch goes by: the first of its set in the same size group.
func _batch_of(index: int) -> int:
	var piece := _pieces[index]
	for i in index:
		if _pieces[i]["set"] == piece["set"] and _pieces[i]["group"] == piece["group"]:
			return KINDS * VARIANTS + i
	return KINDS * VARIANTS + index


## The buffers with the pieces of one set, size group and class (in a cell) put together, under the first shape's key: they
## are drawn as one. `batches` gets the shapes in each, by the key's Z.
@warning_ignore("integer_division")
func _batched(buffers: Dictionary[Vector3i, PackedFloat32Array],
		batches: Dictionary[int, PackedInt32Array]) -> Dictionary[Vector3i, PackedFloat32Array]:
	var out: Dictionary[Vector3i, PackedFloat32Array] = {}
	var keys := buffers.keys()
	keys.sort()
	for key: Vector3i in keys:
		var shape := key.z % _shape_count()
		if shape < KINDS * VARIANTS:
			out[key] = buffers[key]
			continue
		if buffers[key].is_empty():
			continue
		var piece := _pieces[shape - KINDS * VARIANTS]
		var whole := Vector3i(key.x, key.y, key.z - shape + _batch_of(shape - KINDS * VARIANTS))
		if not batches.has(whole.z):
			batches[whole.z] = PackedInt32Array()
		if piece["shape"] not in batches[whole.z]:
			batches[whole.z].append(piece["shape"])
		if not out.has(whole):
			out[whole] = PackedFloat32Array()
		out[whole].append_array(buffers[key])
	return out


## The large and medium scanned pieces again, by class and set, to cast their shadows: in their simplest shapes, since every
## split of the sun's shadow draws them once more. The key's Z is the class times the number of sets, plus the set's number.
@warning_ignore("integer_division")
func _shades(buffers: Dictionary[Vector3i, PackedFloat32Array]) -> Dictionary[Vector3i, PackedFloat32Array]:
	var shades: Dictionary[Vector3i, PackedFloat32Array] = {}
	for key in buffers:
		var piece := key.z % _shape_count() - KINDS * VARIANTS
		var size_class := key.z / _shape_count()
		if piece < 0 or size_class == CLASSES.size() - 1:
			continue
		var whole := Vector3i(0, 0, size_class * piece_sets.size() + piece_sets.find(_pieces[piece]["set"]))
		if not shades.has(whole):
			shades[whole] = PackedFloat32Array()
		shades[whole].append_array(buffers[key])
	var each: Dictionary[int, int] = {}
	for key in shades:
		each[key.z] = piece_sets[key.z % piece_sets.size()].shade_mesh().surface_get_array_len(0) / 3
	return _split(shades, each)


func _add_shades(shades: Dictionary[Vector3i, PackedFloat32Array]) -> void:
	for key in shades:
		var pieces: Resource = piece_sets[key.z % piece_sets.size()]
		var node := _cell(Vector3i.ZERO, shades[key], pieces.shade_mesh(), pieces.fill())
		if key.z >= piece_sets.size():
			var span := _span(shades[key]).size
			node.visibility_range_end = MEDIUM_SHADE_RANGE + 0.5 * maxf(span.x, span.y)
		node.name = "Shade_%d_%d" % [key.z, key.x]
		node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
		add_child(node)


## The triangles a batch's piece counts for when cells are shared out: those of the far version, since only the few cells close
## to the camera are drawn in more.
@warning_ignore("integer_division")
func _batch_share(key: int, shapes: PackedInt32Array) -> int:
	var pieces: Resource = _pieces[key % _shape_count() - KINDS * VARIANTS]["set"]
	return pieces.batch_triangles(shapes)[2]


## How long a piece of a class can be (m).
func _longest_of(size_class: int) -> float:
	return [INF, large_size, small_size][size_class]


## The mesh of a buffer by its key's Z: a batch of a set's shapes, or a shape of the kit or a scan.
@warning_ignore("integer_division")
func _mesh_of(key: int, batches: Dictionary[int, PackedInt32Array], meshes: Array[Mesh],
		coarse: Dictionary[Vector2i, Mesh]) -> Mesh:
	var size_class := key / _shape_count()
	var shape := key % _shape_count()
	if batches.has(key):
		return _pieces[shape - KINDS * VARIANTS]["set"].batch_mesh(batches[key], BATCH_FINEST[size_class], _longest_of(size_class))
	return coarse.get(Vector2i(size_class, shape), meshes[shape])


## Triangles of a mesh of one surface, indexed or not, in full detail.
@warning_ignore("integer_division")
static func _triangles(mesh: Mesh) -> int:
	var surface := mesh as ArrayMesh
	var indices := surface.surface_get_array_index_len(0)
	return (indices if indices > 0 else surface.surface_get_array_len(0)) / 3


## Puts the scans in place of the concrete lumps' cut boxes, and their coarser versions for the smaller classes in
## `coarse`. Returns their materials by mesh index.
func _use_scans(meshes: Array[Mesh], coarse: Dictionary[Vector2i, Mesh]) -> Dictionary[int, Material]:
	var fills: Dictionary[int, Material] = {}
	for i in mini(scan_scenes.size(), VARIANTS):
		if scan_scenes[i] == null:
			continue
		var scene := scan_scenes[i].instantiate()
		var found := scene.find_children("*", "MeshInstance3D", true, false)
		if not found.is_empty():
			var source := (found[0] as MeshInstance3D).mesh
			var index := Kind.CONCRETE * VARIANTS + i
			meshes[index] = _simplified_unit_mesh(source, scan_triangles)
			for size_class in range(1, CLASSES.size()):
				coarse[Vector2i(size_class, index)] = _simplified_unit_mesh(source,
						maxi(20, roundi(scan_triangles * SCAN_DETAIL[size_class])))
			fills[index] = _scan_material(source.surface_get_material(0) as BaseMaterial3D)
		scene.free()
	return fills


## A scan cut down to about `triangles` and fitted into the unit box, keeping its proportions. Normals lean towards the
## facets': weathered rock is rounded, broken concrete is not.
@warning_ignore("integer_division")
static func _simplified_unit_mesh(source: Mesh, triangles: int) -> Mesh:
	var arrays := source.surface_get_arrays(0)
	var simplifier := ImporterMesh.new()
	simplifier.add_surface(Mesh.PRIMITIVE_TRIANGLES, arrays)
	simplifier.generate_lods(25.0, 60.0, [])
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	for lod in simplifier.get_surface_lod_count(0):
		indices = simplifier.get_surface_lod_indices(0, lod)
		if indices.size() / 3 <= triangles:
			break
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
	var box := AABB(points[indices[0]], Vector3.ZERO)
	for index in indices:
		box = box.expand(points[index])
	for cells in range(6, 1, -1):  # generate_lods stops at 60 to 150 triangles for a rock
		if indices.size() / 3 <= triangles:
			break
		indices = _merge_vertices(points, indices, box, cells)
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	var longest := box.get_longest_axis_size()
	for i in range(0, indices.size(), 3):
		var a := points[indices[i]]
		var facet := (points[indices[i + 2]] - a).cross(points[indices[i + 1]] - a).normalized()
		for index in [indices[i], indices[i + 1], indices[i + 2]]:
			tool.set_normal(facet.lerp(normals[index], 0.35).normalized())
			tool.set_uv(uvs[index])
			tool.add_vertex((points[index] - box.get_center()) / longest)
	tool.generate_tangents()
	return tool.commit()


## The triangles left when every vertex moves to the first one found in its cell of a `cells`-wide grid over `box`.
static func _merge_vertices(points: PackedVector3Array, indices: PackedInt32Array, box: AABB, cells: int) -> PackedInt32Array:
	var first: Dictionary[Vector3i, int] = {}
	var merged := PackedInt32Array()
	for i in range(0, indices.size(), 3):
		var corners := PackedInt32Array()
		for index in indices.slice(i, i + 3):
			var cell := Vector3i(((points[index] - box.position) / box.size * (cells - 1)).round())
			if not first.has(cell):
				first[cell] = index
			corners.append(first[cell])
		if corners[0] != corners[1] and corners[1] != corners[2] and corners[2] != corners[0]:
			merged.append_array(corners)
	return merged


static func _scan_material(from: BaseMaterial3D) -> Material:
	var scan := ShaderMaterial.new()
	scan.shader = load(SCAN_SHADER)
	if from != null:
		scan.set_shader_parameter(&"scan_albedo", from.albedo_texture)
		scan.set_shader_parameter(&"scan_normal", from.normal_texture)
		scan.set_shader_parameter(&"scan_arm", from.roughness_texture)
	return scan


## The blots of `rubble_contact.gdshader`, one flat quad per piece (16 floats: transform, colour).
@warning_ignore("integer_division")
func _contact_blots(buffer: PackedFloat32Array) -> MultiMeshInstance3D:
	var quad := PlaneMesh.new()
	quad.size = Vector2.ONE
	quad.material = ShaderMaterial.new()
	(quad.material as ShaderMaterial).shader = load(CONTACT_SHADER)
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_colors = true
	multimesh.mesh = quad
	multimesh.instance_count = buffer.size() / 16
	multimesh.buffer = buffer
	var node := MultiMeshInstance3D.new()
	node.name = "Contacts"
	node.set_meta(&"aaa_rubble", true)
	node.multimesh = multimesh
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	node.visibility_range_end = medium_range
	return node


func _dust_bed_image() -> Image:
	var size := 256
	var noise := FastNoiseLite.new()
	noise.seed = seed
	noise.frequency = 0.02
	noise.fractal_octaves = 4
	var grain := FastNoiseLite.new()
	grain.seed = seed + 1
	grain.frequency = 0.25
	var bed := dust_color.lerp(soil_tint().darkened(0.35), wetness)
	var image := Image.create_empty(size, size, false, Image.FORMAT_RGBA8)
	for py in size:
		for px in size:
			var u := (px + 0.5) / size * 2.0 - 1.0
			var v := (py + 0.5) / size * 2.0 - 1.0
			var r := sqrt(u * u + v * v) * 1.35  # 1.0 at the footprint's edge
			var n := noise.get_noise_2d(px, py) * 0.5 + 0.5
			var g := grain.get_noise_2d(px, py) * 0.5 + 0.5
			var cover := clampf(smoothstep(1.35, 0.6, r + (n - 0.5) * 0.6), 0.0, 1.0)
			cover *= lerpf(0.75, 1.0, g)
			var shade := lerpf(0.8, 1.12, n) * lerpf(0.9, 1.05, g)
			image.set_pixel(px, py, Color(bed.r * shade, bed.g * shade, bed.b * shade, cover))
	return image


func _dust_bed_from_image(image: Image) -> Decal:
	var decal := Decal.new()
	decal.name = "DustBed"
	decal.set_meta(&"aaa_rubble", true)
	decal.texture_albedo = ImageTexture.create_from_image(image)
	decal.texture_normal = dust_normal
	decal.texture_orm = dust_orm
	decal.cull_mask &= ~(DEBRIS_LAYER | CRUMB_LAYER)
	var reach := footprint * 1.35
	if banked:  # half of it lies in the wall
		reach.y *= 2.0
		decal.position.z = -footprint.y * 0.5
	decal.size = Vector3(reach.x, maxf(peak_height, 0.1) * 2.0 + 0.6, reach.y)
	decal.normal_fade = 0.35
	decal.upper_fade = 0.15
	decal.lower_fade = 0.15
	return decal


## The bed of dust and grit: a Decal over the footprint and a third past it, its coverage a noisy falloff
## (deterministic for the seed) so the debris thins out unevenly onto the floor. It leaves the debris itself out.
func _dust_bed() -> Decal:
	return _dust_bed_from_image(_dust_bed_image())


## Ends a near version at `range` meters, fading over the last FAR_FADE of it, where its distant version is already drawn.
static func fade_out(node: GeometryInstance3D, range_end: float) -> void:
	node.visibility_range_end = range_end
	node.visibility_range_end_margin = range_end * FAR_FADE
	node.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF


## `fill` with its shader's `wetness` set, as a copy, so fields that share a material can differ. Materials of other
## shaders and dry fields keep theirs.
static func wetted(fill: Material, amount: float) -> Material:
	if amount <= 0.0 or not fill is ShaderMaterial:
		return fill
	var wet := fill.duplicate() as ShaderMaterial
	wet.set_shader_parameter(&"wetness", amount)
	return wet


static func _kit_material() -> Material:
	var kit := ShaderMaterial.new()
	kit.shader = load(KIT_SHADER)
	return kit
