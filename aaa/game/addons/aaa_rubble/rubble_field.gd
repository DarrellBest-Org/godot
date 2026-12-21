@tool
extends Node3D
## A pile of rubble from up to millions of fragments, cheap enough to draw: the pile is filled as a volume,
## then every fragment buried deeper than its own size is dropped (nobody can see it), and what is left is
## drawn with MultiMesh in cells. Fragments come in three classes by size:
##
## - large: casts shadows, always drawn;
## - medium: no shadow, drawn up to `medium_range` meters;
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
## Share of loose fragments scattered on the floor around the pile, outside the footprint.
@export_range(0.0, 0.5) var spill := 0.08
@export_range(0.5, 100.0, 0.5, "or_greater") var cell_size := 4.0
## Fragment thickness relative to the default (0.65 of their size): lower gives flat shards and slabs.
@export_range(0.05, 1.0, 0.01) var thickness := 0.65
@export var material: Material
## Base colours fragments pick from at random (each is then shaded a little). Empty: grey concrete.
@export var palette: PackedColorArray = PackedColorArray()
## Piles lower than this (meters) get no collision. 0 gives every pile a body.
@export_range(0.0, 10.0, 0.01, "or_greater") var collision_min_height := 0.1
## Footstep surface of the collision body (`aaa_surface` meta, read by addons/aaa_audio/footsteps.gd); a surface
## with no sound set of its own plays the default steps. Without it, steps on a heap in a wet basin sounded as water.
@export var surface := "rubble"

const VARIANTS := 3
const CLASSES: Array[String] = ["large", "medium", "small"]
## Resolution of the pile's collision surface: rings from the middle out, and segments around.
const SURFACE_RINGS := 10
const SURFACE_SEGMENTS := 32

var stats: Dictionary = {}


func _ready() -> void:
	add_to_group(&"aaa_state")
	generate()


## Rebuilds the fragments from the settings. Returns the stats also kept in `stats`.
func generate() -> Dictionary:
	var started := Time.get_ticks_usec()
	for child in get_children():
		if child.has_meta(&"aaa_rubble"):
			remove_child(child)
			child.queue_free()
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	var size_low := maxf(size_min, 0.001)
	var size_high := maxf(size_max, size_low * 1.001)
	var cell := maxf(cell_size, 0.1)
	var share := float(OS.get_environment("AAA_RUBBLE_SCALE")) if OS.has_environment("AAA_RUBBLE_SCALE") else 1.0
	var count := maxi(0, roundi(fragment_count * clampf(share, 0.0, 1.0)))
	var meshes := _fragment_meshes(rng)
	var fill := material if material != null else _default_material()
	# Inverse-CDF sampling of a bounded power law between the sizes; exponent 1 is the log-uniform limit.
	var power := 1.0 - size_exponent
	var log_uniform := absf(power) < 1e-6
	var low := log(size_low) if log_uniform else pow(size_low, power)
	var high := log(size_high) if log_uniform else pow(size_high, power)
	var buffers: Dictionary[Vector3i, PackedFloat32Array] = {}  # (cell x, cell z, class * VARIANTS + variant)
	var counts := {"large": 0, "medium": 0, "small": 0}
	var hidden := 0
	var loose_large: Array = []  # [variant, Transform3D] of large fragments on the floor outside the pile
	var half := footprint * 0.5
	for i in count:
		var loose := rng.randf() < spill
		var angle := rng.randf() * TAU
		# Uniform over the ellipse (sqrt for area); loose pieces land in a ring just outside it.
		var radius := sqrt(rng.randf()) if not loose else rng.randf_range(1.0, 1.35)
		var x := cos(angle) * radius * half.x
		var z := sin(angle) * radius * half.y
		var pick := low + rng.randf() * (high - low)
		var size := exp(pick) if log_uniform else pow(pick, 1.0 / power)
		var surface := height_at(radius)
		var y := rng.randf() * surface
		if surface - y > size:
			hidden += 1
			continue
		var kind := 0 if size >= large_size else (2 if size < small_size else 1)
		counts[CLASSES[kind]] += 1
		var basis := Basis.from_euler(Vector3(rng.randf() * TAU, rng.randf() * TAU, rng.randf() * TAU))
		basis = basis.scaled(Vector3(
				size * rng.randf_range(0.7, 1.3), size * rng.randf_range(0.4, 0.9) * thickness / 0.65,
				size * rng.randf_range(0.7, 1.3)))
		var origin := Vector3(x, y + size * 0.25, z)
		var variant := rng.randi() % VARIANTS  # drawn here, as before, so a seed still gives the same pile
		var key := Vector3i(floori(x / cell), floori(z / cell), kind * VARIANTS + variant)
		if kind == 0 and loose:
			loose_large.append([variant, Transform3D(basis, origin)])
		if not buffers.has(key):
			buffers[key] = PackedFloat32Array()
		var shade := rng.randf_range(0.72, 1.0)
		var base := Color(1, 1, 1) if palette.is_empty() else palette[rng.randi() % palette.size()]
		buffers[key].append_array(PackedFloat32Array([
			basis.x.x, basis.y.x, basis.z.x, origin.x,
			basis.x.y, basis.y.y, basis.z.y, origin.y,
			basis.x.z, basis.y.z, basis.z.z, origin.z,
			base.r * shade, base.g * shade * rng.randf_range(0.96, 1.0), base.b * shade * rng.randf_range(0.9, 1.0), 1.0,
		]))
	var instances := 0
	var keys := buffers.keys()
	keys.sort()
	var fingerprint := 0
	for key: Vector3i in keys:
		instances += 1
		fingerprint = hash([fingerprint, key, hash(buffers[key])])
		add_child(_cell(key, buffers[key], meshes[key.z % VARIANTS], fill))
	var collision := {"surface_triangles": 0, "hulls": 0}
	if peak_height >= collision_min_height:
		collision = _collision(meshes, loose_large)
	stats = {
		"requested": count,
		"fingerprint": str(fingerprint),
		"drawn": counts["large"] + counts["medium"] + counts["small"],
		"hidden": hidden,
		"large": counts["large"],
		"medium": counts["medium"],
		"small": counts["small"],
		"multimeshes": instances,
		"collision_triangles": collision["surface_triangles"],
		"collision_hulls": collision["hulls"],
		"seconds": (Time.get_ticks_usec() - started) / 1000000.0,
	}
	return stats


## The pile's surface height at a normalized radius (0 at the middle, 1 at the edge of the footprint).
func height_at(radius: float) -> float:
	if radius >= 1.0:
		return 0.0
	return peak_height * pow(1.0 - radius * radius, 1.5)


## One static body: the pile's surface as a triangle mesh over its ellipse, and a convex hull per loose large
## fragment (its own mesh, transformed, so it matches what is drawn). Returns the counts for the stats.
@warning_ignore("integer_division")
func _collision(meshes: Array[Mesh], loose_large: Array) -> Dictionary:
	var body := StaticBody3D.new()
	body.name = "Collision"
	body.set_meta(&"aaa_rubble", true)
	body.set_meta(&"aaa_surface", surface)
	body.add_to_group(&"aaa_no_reference")  # the Blender reference export would turn the trimesh into a mesh
	var half := footprint * 0.5
	var point := func(ring: int, segment: int) -> Vector3:
		var radius := float(ring) / SURFACE_RINGS
		var angle := TAU * segment / SURFACE_SEGMENTS
		return Vector3(cos(angle) * radius * half.x, height_at(radius), sin(angle) * radius * half.y)
	var faces := PackedVector3Array()
	for ring in SURFACE_RINGS:
		for segment in SURFACE_SEGMENTS:
			var a: Vector3 = point.call(ring, segment)
			var b: Vector3 = point.call(ring, segment + 1)
			var c: Vector3 = point.call(ring + 1, segment + 1)
			var d: Vector3 = point.call(ring + 1, segment)
			# Godot's front faces are clockwise from above; ring 0's a and b are both the middle, so its fan is a, d, c.
			faces.append_array([a, d, c] if ring == 0 else [a, c, b, a, d, c])
	var surface := ConcavePolygonShape3D.new()
	surface.set_faces(faces)
	var shape := CollisionShape3D.new()
	shape.name = "Surface"
	shape.shape = surface
	body.add_child(shape)
	for entry: Array in loose_large:
		var at: Transform3D = entry[1]
		var hull := ConvexPolygonShape3D.new()
		hull.points = at * meshes[entry[0]].get_faces()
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
	var kind: int = key.z / VARIANTS
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_colors = true
	multimesh.mesh = mesh
	multimesh.instance_count = buffer.size() >> 4  # 12 transform + 4 color floats each
	multimesh.buffer = buffer
	var node := MultiMeshInstance3D.new()
	node.name = "%s_%d_%d_%d" % [CLASSES[kind], key.x, key.y, key.z % VARIANTS]
	node.set_meta(&"aaa_rubble", true)
	node.multimesh = multimesh
	node.material_override = fill
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	node.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if kind == 0
			else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
	if kind > 0:
		node.visibility_range_end = medium_range if kind == 1 else small_range
		node.visibility_range_end_margin = node.visibility_range_end * 0.15
		node.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
	return node


## Angular fragments: two jittered slabs and a jittered icosahedron, flat shaded, about one unit across.
static func _fragment_meshes(rng: RandomNumberGenerator) -> Array[Mesh]:
	var meshes: Array[Mesh] = []
	for variant in VARIANTS:
		var corners: PackedVector3Array = []
		var faces: Array = []
		if variant < 2:
			for i in 8:
				corners.append(Vector3(
						(0.5 if i & 1 else -0.5) + rng.randf_range(-0.12, 0.12),
						(0.5 if i & 2 else -0.5) + rng.randf_range(-0.12, 0.12),
						(0.5 if i & 4 else -0.5) + rng.randf_range(-0.12, 0.12)))
			faces = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
		else:
			var t := (1.0 + sqrt(5.0)) / 2.0
			for p in [[-1, t, 0], [1, t, 0], [-1, -t, 0], [1, -t, 0], [0, -1, t], [0, 1, t], [0, -1, -t],
					[0, 1, -t], [t, 0, -1], [t, 0, 1], [-t, 0, -1], [-t, 0, 1]]:
				corners.append(Vector3(p[0], p[1], p[2]).normalized() * 0.5 * rng.randf_range(0.8, 1.1))
			faces = [[0, 11, 5], [0, 5, 1], [0, 1, 7], [0, 7, 10], [0, 10, 11], [1, 5, 9], [5, 11, 4],
					[11, 10, 2], [10, 7, 6], [7, 1, 8], [3, 9, 4], [3, 4, 2], [3, 2, 6], [3, 6, 8], [3, 8, 9],
					[4, 9, 5], [2, 4, 11], [6, 2, 10], [8, 6, 7], [9, 8, 1]]
		var tool := SurfaceTool.new()
		tool.begin(Mesh.PRIMITIVE_TRIANGLES)
		for face: Array in faces:
			for k in range(1, face.size() - 1):  # a fan over each face
				var a := corners[face[0]]
				var b := corners[face[k]]
				var c := corners[face[k + 1]]
				var middle := (a + b + c) / 3.0
				# Godot draws clockwise triangles as front faces: wind each one clockwise seen from outside.
				if (b - a).cross(c - a).dot(middle) > 0.0:
					var swap := b
					b = c
					c = swap
				var outward := (c - a).cross(b - a).normalized()
				for corner in [a, b, c]:
					tool.set_normal(outward)
					tool.add_vertex(corner)
		meshes.append(tool.commit())
	return meshes


static func _default_material() -> StandardMaterial3D:
	var concrete := StandardMaterial3D.new()
	concrete.albedo_color = Color(0.62, 0.6, 0.57)
	concrete.roughness = 0.92
	concrete.vertex_color_use_as_albedo = true
	return concrete
