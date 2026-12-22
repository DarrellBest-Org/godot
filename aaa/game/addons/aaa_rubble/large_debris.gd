@tool
extends Node3D
## The big pieces that make a heap read as a collapse: broken timbers with splintered ends and slabs of concrete screed
## with their tiles still on. Each lies on the heap named by `heap` (rubble_field.gd, asked through its `surface_at`):
## propped on the highest points under it and never sunk deeper than `sink`. Deterministic for a `seed`, generated when
## the scene loads, nothing stored. Every piece casts shadows; `solid` gives each a collision box.

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const Resting := preload("res://addons/aaa_rubble/resting.gd")
const TIMBER_SHADER := "res://addons/aaa_rubble/rubble_timber.gdshader"
## Kind of the slabs for rubble_kit.gdshader: concrete with a tiled front.
const TILED_SLAB := 4.0
const STRIPS := 6
const SEGMENTS := 5
const SLAB_SHAPES := 4
## How thick a splintered end is in the distant version, as a share of the timber: the middle of what `_add_timber` draws.
const FAR_SPLINTER := 0.4

## The rubble field the pieces lie on; this node must share its position. Empty: a flat floor at Y = 0.
@export var heap: NodePath
@export var seed := 1
## Where the middles of the pieces fall (meters, X and Z, an ellipse's diameters).
@export var footprint := Vector2(4.0, 3.0)
## Walls and other limits, in this node's X and Z: pieces that would reach past them are placed again.
@export var bounds := Rect2(-100.0, -100.0, 200.0, 200.0)
@export_range(0, 200) var timber_count := 10
@export var timber_length := Vector2(0.7, 2.4)
@export var timber_width := Vector2(0.06, 0.18)
@export var timber_thickness := Vector2(0.022, 0.06)
@export_range(0, 200) var slab_count := 6
@export var slab_size := Vector2(0.3, 0.8)
@export var slab_thickness := Vector2(0.05, 0.1)
## Glaze of the tiles on the slabs, one colour a slab.
@export var glaze_colors := PackedColorArray([Color(0.4, 0.58, 0.5), Color(0.7, 0.71, 0.67)])
## How deep a piece may sink into the heap (meters).
@export_range(0.0, 0.2, 0.005) var sink := 0.03
## ShaderMaterial of rubble_timber.gdshader with its wood scan. Empty: the shader without a scan.
@export var timber_material: Material
## Material of the slabs (rubble_kit.gdshader). Empty: the shader's defaults.
@export var slab_material: Material
## 0 dry, 1 soaked, as on the heap.
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## From this distance (meters) the timbers are plain planks and the slabs share one shape, a sixth of the triangles in two
## draw calls. 0: never.
@export_range(0.0, 200.0, 0.5, "or_greater") var far_range := 20.0
## A collision box for each piece. Off by default: the heap under them is solid already, and loose planks a few
## centimeters thick would snag a player walking over it.
@export var solid := false
## Footstep surface of the collision body.
@export var surface := "rubble"

var stats: Dictionary = {}
var _resting: Resting


func _ready() -> void:
	add_to_group(&"aaa_state")
	generate()


## Rebuilds the pieces from the settings. Returns the stats also kept in `stats`.
func generate() -> Dictionary:
	for child in get_children():
		if child.has_meta(&"aaa_rubble"):
			remove_child(child)
			child.queue_free()
	_resting = Resting.new()
	_resting.heap = get_node_or_null(heap) if not heap.is_empty() else null
	_resting.footprint = footprint
	_resting.bounds = bounds
	_resting.sink = sink
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	var body := StaticBody3D.new()  # kept only when `solid`
	body.name = "Collision"
	body.set_meta(&"aaa_rubble", true)
	body.set_meta(&"aaa_surface", surface)
	body.add_to_group(&"aaa_no_reference")
	stats = {"timbers": 0, "slabs": 0, "highest_gap": 0.0, "triangles": 0, "far_triangles": 0}
	if slab_count > 0:
		add_child(_slabs(rng, body))
	if timber_count > 0:
		_timbers(rng, body)
	stats["highest_gap"] = _resting.highest_gap
	stats["shapes"] = body.get_child_count() if solid else 0
	if solid:
		add_child(body)
	else:
		body.free()
	return stats


func aaa_get_state() -> Dictionary:
	return {"large_debris": {String(name): stats}}


func _add_shape(body: StaticBody3D, extent: Vector3, at: Transform3D) -> void:
	var box := BoxShape3D.new()
	box.size = extent
	var shape := CollisionShape3D.new()
	shape.name = "Piece%d" % body.get_child_count()
	shape.shape = box
	shape.transform = at
	body.add_child(shape)


func _slabs(rng: RandomNumberGenerator, body: StaticBody3D) -> Node3D:
	var root := Node3D.new()
	root.name = "Slabs"
	root.set_meta(&"aaa_rubble", true)
	var shapes: Array[Mesh] = []
	for i in SLAB_SHAPES:
		shapes.append(_slab_mesh(rng))
	var fill := RubbleField.wetted(slab_material if slab_material != null else RubbleField._kit_material(), wetness)
	var buffers: Array[PackedFloat32Array] = []
	buffers.resize(SLAB_SHAPES)
	for i in slab_count:
		var across := rng.randf_range(slab_size.x, slab_size.y)
		var extent := Vector3(across, rng.randf_range(slab_thickness.x, slab_thickness.y), across * rng.randf_range(0.6, 0.95))
		var at := _resting.rest(rng, extent)
		if at.basis.determinant() == 0.0:
			continue
		var basis := at.basis.scaled_local(extent)
		var glaze := glaze_colors[rng.randi() % glaze_colors.size()] if not glaze_colors.is_empty() else Color.WHITE
		buffers[i % SLAB_SHAPES].append_array(PackedFloat32Array([
			basis.x.x, basis.y.x, basis.z.x, at.origin.x,
			basis.x.y, basis.y.y, basis.z.y, at.origin.y,
			basis.x.z, basis.y.z, basis.z.z, at.origin.z,
			glaze.r, glaze.g, glaze.b, 1.0,
			TILED_SLAB, rng.randf(), 0.0, extent.y * 0.5]))
		_add_shape(body, extent * Vector3(0.85, 1.0, 0.85), at)
		stats["slabs"] += 1
	var all := PackedFloat32Array()
	for i in SLAB_SHAPES:
		if buffers[i].is_empty():
			continue
		all.append_array(buffers[i])
		root.add_child(_slab_node(buffers[i], shapes[i], fill, false))
	if far_range > 0.0 and not all.is_empty():
		root.add_child(_slab_node(all, shapes[0], fill, true))
	return root


@warning_ignore("integer_division")
func _slab_node(buffer: PackedFloat32Array, mesh: Mesh, fill: Material, far: bool) -> MultiMeshInstance3D:
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_colors = true
	multimesh.use_custom_data = true
	multimesh.mesh = mesh
	multimesh.instance_count = buffer.size() / 20
	multimesh.buffer = buffer
	var node := MultiMeshInstance3D.new()
	node.multimesh = multimesh
	_finish(node, fill, far, (mesh as ArrayMesh).surface_get_array_len(0) / 3 * multimesh.instance_count)
	return node


## What every drawn node of the debris shares, and the distances it is drawn between.
func _finish(node: GeometryInstance3D, fill: Material, far: bool, triangles: int) -> void:
	node.material_override = fill
	node.layers = RubbleField.DEBRIS_LAYER
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	stats["far_triangles" if far else "triangles"] += triangles
	if far:
		node.name = "Far"
		node.visibility_range_begin = far_range * (1.0 - RubbleField.FAR_FADE)
	elif far_range > 0.0:
		RubbleField.fade_out(node, far_range)


## A torn piece of screed in a unit box: a flat front and back, the outline broken by many short cuts.
static func _slab_mesh(rng: RandomNumberGenerator) -> Mesh:
	var faces := RubbleField._box_faces(RubbleField.Kind.PLASTER)
	var turn := rng.randf() * TAU
	for i in 11:
		var angle := turn + TAU * i / 11.0 + rng.randf_range(-0.2, 0.2)
		var normal := Vector3(cos(angle), rng.randf_range(-0.2, 0.2), sin(angle)).normalized()
		faces = RubbleField.clip_faces(faces, Plane(normal, rng.randf_range(0.33, 0.52)))
	return RubbleField._mesh_from_faces(faces)


func _timbers(rng: RandomNumberGenerator, body: StaticBody3D) -> void:
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	var far_tool := SurfaceTool.new()
	far_tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in timber_count:
		var extent := Vector3(rng.randf_range(timber_length.x, timber_length.y),
				rng.randf_range(timber_thickness.x, timber_thickness.y), rng.randf_range(timber_width.x, timber_width.y))
		var at := _resting.rest(rng, extent)
		if at.basis.determinant() == 0.0:
			continue
		_add_timber(tool, far_tool, rng, extent, at)
		_add_shape(body, extent, at)
		stats["timbers"] += 1
	if stats["timbers"] == 0:  # none fits inside `bounds`
		return
	var fill := timber_material
	if fill == null:
		fill = ShaderMaterial.new()
		(fill as ShaderMaterial).shader = load(TIMBER_SHADER)
	fill = RubbleField.wetted(fill, wetness)
	for far: bool in ([false, true] if far_range > 0.0 else [false]):
		var from := far_tool if far else tool
		from.generate_tangents()
		var node := MeshInstance3D.new()
		node.mesh = from.commit()
		@warning_ignore("integer_division")
		_finish(node, fill, far, (node.mesh as ArrayMesh).surface_get_array_len(0) / 3)
		node.name = "FarTimbers" if far else "Timbers"
		node.set_meta(&"aaa_rubble", true)
		add_child(node)


## One timber as strips along its grain that end at different lengths, so a snapped end is splintered; a sawn end is
## square. The whole piece bows a little. `far_tool` takes the same timber as one plank between the strips' mean ends.
func _add_timber(tool: SurfaceTool, far_tool: SurfaceTool, rng: RandomNumberGenerator, extent: Vector3, at: Transform3D) -> void:
	var random := rng.randf()
	var bow := rng.randf_range(-0.012, 0.012) * extent.x
	var uv_offset := Vector2(rng.randf(), rng.randf())
	var broken := [rng.randf() < 0.75, rng.randf() < 0.75]
	var width := extent.z / STRIPS
	var mean_ends := Vector2.ZERO
	for strip in STRIPS:
		var z0 := -extent.z * 0.5 + strip * width
		var ends := [-0.5 * extent.x, 0.5 * extent.x]
		for side in 2:
			if broken[side]:
				ends[side] += (1.0 if side == 0 else -1.0) * pow(rng.randf(), 1.5) * minf(0.22, extent.x * 0.2)
		mean_ends += Vector2(ends[0], ends[1]) / STRIPS
		var rings: Array[PackedVector3Array] = []
		var fresh := PackedFloat32Array()
		for k in SEGMENTS + 3:  # an extra ring near each end, where the splinter starts to thin
			var t := clampf((k - 1.0) / SEGMENTS, 0.0, 1.0)
			var x: float = lerpf(ends[0], ends[1], t)
			if k == 1:
				x += minf(0.07, extent.x * 0.1)
			elif k == SEGMENTS + 1:
				x -= minf(0.07, extent.x * 0.1)
			var side := 0 if k == 0 else (1 if k == SEGMENTS + 2 else -1)
			var thin: float = rng.randf_range(0.15, 0.6) if side >= 0 and broken[side] else 1.0
			var y := bow * (1.0 - pow(2.0 * x / extent.x, 2.0))
			var half := extent.y * 0.5
			var drop := half * (1.0 - thin) * rng.randf_range(-1.0, 1.0)
			rings.append(PackedVector3Array([
				Vector3(x, y + drop + half * thin, z0), Vector3(x, y + drop + half * thin, z0 + width),
				Vector3(x, y + drop - half * thin, z0 + width), Vector3(x, y + drop - half * thin, z0)]))
			fresh.append(1.0 if side >= 0 and broken[side] else 0.0)
		_add_beam(tool, at, rings, fresh, random, uv_offset)
	if far_range <= 0.0:
		return
	var taper := minf(0.07, extent.x * 0.1)
	var plank: Array[PackedVector3Array] = []
	for x: float in [mean_ends.x, mean_ends.x + taper, 0.5 * (mean_ends.x + mean_ends.y), mean_ends.y - taper, mean_ends.y]:
		var splintered: bool = (x == mean_ends.x and broken[0]) or (x == mean_ends.y and broken[1])
		var half := extent.y * 0.5 * (FAR_SPLINTER if splintered else 1.0)
		var y := bow * (1.0 - pow(2.0 * x / extent.x, 2.0))
		var z := extent.z * 0.5
		plank.append(PackedVector3Array([Vector3(x, y + half, -z), Vector3(x, y + half, z), Vector3(x, y - half, z), Vector3(x, y - half, -z)]))
	_add_beam(far_tool, at, plank, PackedFloat32Array([float(broken[0]), 0.0, 0.0, 0.0, float(broken[1])]), random, uv_offset)


## Four-sided rings joined along the grain, closed at both ends. `fresh`: how newly broken each ring's wood is.
func _add_beam(tool: SurfaceTool, at: Transform3D, rings: Array[PackedVector3Array], fresh: PackedFloat32Array, random: float,
		uv_offset: Vector2) -> void:
	for k in rings.size() - 1:
		for edge in 4:
			var next := (edge + 1) % 4
			_add_quad(tool, at, [rings[k][edge], rings[k + 1][edge], rings[k + 1][next], rings[k][next]],
					[fresh[k], fresh[k + 1], fresh[k + 1], fresh[k]], edge, random, uv_offset)
	_add_quad(tool, at, [rings[0][0], rings[0][1], rings[0][2], rings[0][3]], [fresh[0], fresh[0], fresh[0], fresh[0]], 4, random, uv_offset)
	var last := rings.size() - 1
	_add_quad(tool, at, [rings[last][3], rings[last][2], rings[last][1], rings[last][0]],
			[fresh[last], fresh[last], fresh[last], fresh[last]], 4, random, uv_offset)


## A quad given clockwise from outside (Godot's front faces) in the timber's own space; `face` picks which axes the grain is laid on.
func _add_quad(tool: SurfaceTool, at: Transform3D, corners: Array, fresh: Array, face: int, random: float,
		uv_offset: Vector2) -> void:
	var normal := (corners[2] - corners[0] as Vector3).cross(corners[1] - corners[0] as Vector3)
	if normal.length_squared() < 1e-14:
		normal = Vector3.UP
	normal = at.basis * normal.normalized()
	for index: int in [0, 1, 2, 0, 2, 3]:
		var p: Vector3 = corners[index]
		var placed := at * p
		var across := p.z if face == 0 or face == 2 else p.y
		var uv := Vector2(across, p.x) if face < 4 else Vector2(p.z, p.y)
		tool.set_normal(normal)
		tool.set_uv(uv / 0.6 + uv_offset)
		tool.set_uv2(Vector2(maxf(0.0, placed.y - _resting.ground(placed.x, placed.z)), 0.0))
		tool.set_color(Color(random, fresh[index], 0.0))
		tool.add_vertex(placed)
