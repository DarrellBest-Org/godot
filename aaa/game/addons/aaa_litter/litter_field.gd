@tool
extends Node3D
## Litter for a floor, a street or a room: loose paper, newspaper, corrugated cardboard and tied rubbish bags. It gathers
## in drifts and along walls with bare floor between, lies on the floor, on a heap or on banked soil, and on itself.
## Deterministic for a `seed`, placed when the scene loads, nothing stored. Each mesh variant is one MultiMesh.
##
## The parts: litter_paper.gd and litter_card.gd make the meshes, sources/make_litter_bags.py made the bags,
## litter_layout.gd decides where pieces lie.

const Card := preload("res://addons/aaa_litter/litter_card.gd")
const Layout := preload("res://addons/aaa_litter/litter_layout.gd")
const Paper := preload("res://addons/aaa_litter/litter_paper.gd")
const Print := preload("res://addons/aaa_litter/litter_print.gd")
const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const PAPER_SHADER := "res://addons/aaa_litter/litter_paper.gdshader"
const CARD_SHADER := "res://addons/aaa_litter/litter_card.gdshader"
const BAG_SHADER := "res://addons/aaa_litter/litter_bag.gdshader"
const BAG_SCENE := "res://addons/aaa_litter/bags/litter_bags.glb"
const BAG_NORMALS := "res://addons/aaa_litter/bags/litter_bag_normals.png"
## Seed of the mesh variants: every field draws the same shapes, so they are made once.
const SHAPES := 7
## Points of a bag's collision hull.
const HULL_DIRECTIONS := 40

@export var seed := 1
## The floor covered, centred on this node (meters, X and Z). Nothing reaches past it.
@export var area := Vector2(6.0, 4.0)
## Multiplies every count below.
@export_range(0.0, 10.0, 0.01, "or_greater") var density := 1.0

@export_group("Counts")
## Office sheets: flat, curled, crumpled, torn, and sodden where it is wet.
@export_range(0, 2000) var sheet_count := 26
## Small torn-off bits.
@export_range(0, 5000) var scrap_count := 60
@export_range(0, 500) var newspaper_count := 5
## Knocked-down cartons and torn pieces of cardboard.
@export_range(0, 500) var card_count := 7
## Cartons that caved in standing open.
@export_range(0, 100) var box_count := 1
@export_range(0, 100) var bag_count := 3

@export_group("Placement")
## 0 spreads the litter evenly, 1 leaves the floor between the drifts almost bare.
@export_range(0.0, 1.0, 0.01) var clustering := 0.8
## Walls and kerbs litter gathers along, as pairs of points (X, Z) in this node's space. Empty: the edges of `area`.
@export var walls := PackedVector2Array()
## How far from a wall a drift reaches (meters).
@export_range(0.05, 5.0, 0.01) var drift_width := 0.45
## What the litter lies on, sharing this node's transform: a rubble heap (`surface_at`) or banked soil (`height_at`).
## Empty: a flat floor at Y = 0.
@export var ground: NodePath
## Boxes to keep clear, in this node's space: doorways, walk routes, furniture. Their height does not matter.
@export var exclude: Array[AABB] = []

@export_group("Look")
## 0 dry, 1 soaked: more sheets lie sodden on the floor, card and paper darken, water stands on the bags.
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## 0 fresh, 1 trodden in, stained and grey.
@export_range(0.0, 1.0, 0.01) var dirt := 0.6
@export var soil_color := Color(0.57, 0.495, 0.405)
@export var paper_colors := PackedColorArray([Color(0.86, 0.85, 0.81), Color(0.82, 0.80, 0.74), Color(0.84, 0.80, 0.68),
		Color(0.74, 0.77, 0.77)])
@export var newspaper_color := Color(0.74, 0.72, 0.66)
@export var card_colors := PackedColorArray([Color(0.64, 0.49, 0.34), Color(0.58, 0.44, 0.31), Color(0.69, 0.56, 0.41)])
## Dark colours give black sacks; paler ones thin film that shows what is in it.
@export var bag_colors := PackedColorArray([Color(0.055, 0.056, 0.06), Color(0.72, 0.74, 0.75)])

@export_group("Cost")
## Not drawn past this distance (meters); scraps go at a third of it. 0: always.
@export_range(0.0, 500.0, 0.5, "or_greater") var draw_range := 45.0
## Off: what lies flat (sheets, newspapers, card) casts no shadow, which saves its triangles in every light's shadow
## pass. Boxes and bags always do.
@export var flat_shadows := true
## A convex hull for each bag. Paper and card never have collision.
@export var solid_bags := false
## Footstep surface of the bags' collision.
@export var surface := "rubble"

var stats: Dictionary = {}
var _layout: Layout
var _rng: RandomNumberGenerator
var _contacts := PackedFloat32Array()
var _fingerprint := 0

static var _shapes: Dictionary[StringName, Array] = {}
static var _imprints: Dictionary[Mesh, Layout.Imprint] = {}


func _ready() -> void:
	add_to_group(&"aaa_state")
	generate()


## Lays the litter from the settings. Returns the stats also kept in `stats`.
func generate() -> Dictionary:
	var started := Time.get_ticks_usec()
	for child in get_children():
		if child.has_meta(&"aaa_litter"):
			remove_child(child)
			child.queue_free()
	_make_shapes()
	_rng = RandomNumberGenerator.new()
	_rng.seed = seed
	_layout = Layout.new()
	_layout.area = area
	_layout.walls = walls if not walls.is_empty() else _edges()
	_layout.exclude = exclude
	_layout.ground_node = get_node_or_null(ground) if not ground.is_empty() else null
	_layout.clustering = clustering
	_layout.drift_width = drift_width
	_layout.begin(_rng)
	_contacts.clear()
	_fingerprint = 0
	stats = {"sheets": 0, "scraps": 0, "newspapers": 0, "cards": 0, "boxes": 0, "bags": 0, "skipped": 0, "triangles": 0,
			"multimeshes": 0, "shapes": 0}
	# Heavy things first; paper blows in last and lies on and against them. A heap's own lumps are not gaps under a piece.
	var rough := 0.05 if _layout.ground_node != null else 0.0
	_lay_bags(rough)
	var boxes := _lay(&"boxes", _shapes[&"boxes"], box_count, 0.9, 0.012 + rough, Vector2(0.85, 1.15), card_colors)
	var cards := _lay(&"cards", _shapes[&"flat"], card_count, 0.6, 0.012 + rough, Vector2(0.8, 1.15), card_colors)
	var card_fill := _material(CARD_SHADER)
	card_fill.set_shader_parameter(&"print", Print.texture())
	_draw(&"Box", _shapes[&"boxes"], boxes, card_fill, draw_range)
	_draw(&"Card", _shapes[&"flat"], cards, card_fill, draw_range)
	var news := _lay(&"newspapers", _shapes[&"news"], newspaper_count, 0.35, 0.007 + rough, Vector2(0.94, 1.04),
			PackedColorArray([newspaper_color]))
	var sheets := _lay(&"sheets", _shapes[&"sheets"], sheet_count, 0.35, 0.007 + rough, Vector2(0.92, 1.05), paper_colors)
	var paper_fill := _material(PAPER_SHADER)
	paper_fill.set_shader_parameter(&"print", Print.texture())
	_draw(&"News", _shapes[&"news"], news, paper_fill, draw_range)
	_draw(&"Sheet", _shapes[&"sheets"], sheets, paper_fill, draw_range)
	var scraps := _lay(&"scraps", _shapes[&"scraps"], scrap_count, 0.2, 0.004 + rough, Vector2(0.018, 0.085), paper_colors)
	var scrap_fill := paper_fill.duplicate() as ShaderMaterial
	scrap_fill.set_shader_parameter(&"scraps", true)
	_draw(&"Scrap", _shapes[&"scraps"], scraps, scrap_fill, draw_range / 3.0, RubbleField.CRUMB_LAYER)
	_draw_contacts()
	stats["widest_gap"] = _layout.widest_gap
	stats["fingerprint"] = _fingerprint
	stats["seconds"] = (Time.get_ticks_usec() - started) / 1e6
	_layout = null
	return stats


func aaa_get_state() -> Dictionary:
	return {"litter": {String(name): stats}}


static func _make_shapes() -> void:
	if not _shapes.is_empty():
		return
	_shapes[&"sheets"] = Paper.sheets(SHAPES)
	_shapes[&"news"] = Paper.newspapers(SHAPES)
	_shapes[&"scraps"] = Paper.scraps(SHAPES)
	_shapes.merge(Card.pieces(SHAPES))
	var bags: Array[Mesh] = []
	var scene := (load(BAG_SCENE) as PackedScene).instantiate()
	for child in scene.find_children("*", "MeshInstance3D", true, false):
		bags.append((child as MeshInstance3D).mesh)
	scene.free()
	_shapes[&"bags"] = bags
	for kind in _shapes:
		for mesh: Mesh in _shapes[kind]:
			# Scraps are a unit across and drawn centimeters wide.
			_imprints[mesh] = Layout.Imprint.of(mesh, 0.2 if kind == &"scraps" else Layout.CELL)


func _edges() -> PackedVector2Array:
	var half := area * 0.5
	var corners: Array[Vector2] = [-half, Vector2(half.x, -half.y), half, Vector2(-half.x, half.y)]
	var pairs := PackedVector2Array()
	for i in 4:
		pairs.append_array([corners[i], corners[(i + 1) % 4]])
	return pairs


## Lays `count` pieces of one kind and returns a MultiMesh buffer for each of its shapes.
func _lay(kind: StringName, shapes: Array, count: int, to_walls: float, gap: float, scales: Vector2,
		colors: PackedColorArray, beside := PackedVector2Array()) -> Array[PackedFloat32Array]:
	var buffers: Array[PackedFloat32Array] = []
	buffers.resize(shapes.size())
	var first_color := _rng.randi()
	for i in roundi(count * density):
		var shape := _pick_shape(kind, i, shapes.size())
		var scale_by := _rng.randf_range(scales.x, scales.y)
		if kind == &"scraps":  # many small, few large
			scale_by = lerpf(scales.x, scales.y, pow(_rng.randf(), 2.0))
		var place := _layout.lay(_imprints[shapes[shape]], scale_by, to_walls, gap, beside)
		if place.basis.determinant() == 0.0:
			stats["skipped"] += 1
			continue
		var color := colors[(first_color + i * 7 + i / 5) % colors.size()] if not colors.is_empty() else Color.WHITE
		var random := _rng.randf()
		color = color * (0.93 + 0.12 * random)
		var b := place.basis
		buffers[shape].append_array(PackedFloat32Array([b.x.x, b.y.x, b.z.x, place.origin.x, b.x.y, b.y.y, b.z.y, place.origin.y,
				b.x.z, b.y.z, b.z.z, place.origin.z, color.r, color.g, color.b, random]))
		stats[kind] += 1
		if beside.size() > 0 or kind == &"bags":
			beside.append(Vector2(place.origin.x, place.origin.z))
		if kind == &"bags" or kind == &"boxes" or (kind == &"sheets" and Paper.is_ball(shape)):
			_add_contact(place, (shapes[shape] as Mesh).get_aabb())
	return buffers


## Shapes go round in turn, so no two neighbours in the count are copies; wet sheets are mostly the sodden one.
func _pick_shape(kind: StringName, index: int, count: int) -> int:
	if kind == &"sheets":
		var sodden := Paper.sodden_index()
		if _rng.randf() < 0.08 + 0.6 * wetness:
			return sodden
		return index % sodden
	if kind == &"newspapers" and _rng.randf() < 0.5 * wetness:
		return count - 1
	return index % count


func _lay_bags(rough: float) -> void:
	var shapes := _shapes[&"bags"]
	var buffers := _lay(&"bags", shapes, bag_count, 1.0, 0.02 + rough, Vector2(0.92, 1.18), bag_colors)
	for i in shapes.size():
		var fill := _material(BAG_SHADER)
		fill.set_shader_parameter(&"soiling", dirt * 0.5)  # film sheds dirt
		fill.set_shader_parameter(&"normals", load(BAG_NORMALS))
		fill.set_shader_parameter(&"tile", float(i))
		fill.set_shader_parameter(&"tiles", float(shapes.size()))
		_draw(StringName("Bag%d" % i), [shapes[i]], [buffers[i]] as Array[PackedFloat32Array], fill, draw_range)
	if not solid_bags or stats["bags"] == 0:
		return
	var body := StaticBody3D.new()
	body.name = "Collision"
	body.set_meta(&"aaa_litter", true)
	body.set_meta(&"aaa_surface", surface)
	body.add_to_group(&"aaa_no_reference")
	for i in shapes.size():
		var hull := _hull(shapes[i])
		for at in range(0, buffers[i].size(), 16):
			var place := _transform(buffers[i], at)
			var points := PackedVector3Array()
			for point in hull:
				points.append(place.basis * point)
			var convex := ConvexPolygonShape3D.new()
			convex.points = points
			var shape := CollisionShape3D.new()
			shape.shape = convex
			shape.position = place.origin
			body.add_child(shape)
	stats["shapes"] = body.get_child_count()
	add_child(body)


## The mesh's farthest points in directions spread evenly over the sphere.
static func _hull(mesh: Mesh) -> PackedVector3Array:
	var corners: PackedVector3Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var hull := PackedVector3Array()
	for i in HULL_DIRECTIONS:
		var height := 1.0 - 2.0 * (i + 0.5) / HULL_DIRECTIONS
		var flat := Vector2.from_angle(i * 2.39996) * sqrt(1.0 - height * height)
		var way := Vector3(flat.x, height, flat.y)
		var farthest := corners[0]
		for corner in corners:
			if corner.dot(way) > farthest.dot(way):
				farthest = corner
		if not hull.has(farthest):
			hull.append(farthest)
	return hull


static func _transform(buffer: PackedFloat32Array, at: int) -> Transform3D:
	return Transform3D(Vector3(buffer[at], buffer[at + 4], buffer[at + 8]), Vector3(buffer[at + 1], buffer[at + 5], buffer[at + 9]),
			Vector3(buffer[at + 2], buffer[at + 6], buffer[at + 10]), Vector3(buffer[at + 3], buffer[at + 7], buffer[at + 11]))


func _material(shader: String) -> ShaderMaterial:
	var fill := ShaderMaterial.new()
	fill.shader = load(shader)
	fill.set_shader_parameter(&"wetness", wetness)
	fill.set_shader_parameter(&"soiling", dirt)
	fill.set_shader_parameter(&"dust", dirt * 0.55)
	fill.set_shader_parameter(&"grime", dirt * 0.5)
	fill.set_shader_parameter(&"soil_color", soil_color)
	return fill


@warning_ignore("integer_division")
func _draw(label: StringName, shapes: Array, buffers: Array[PackedFloat32Array], fill: Material, reach: float,
		layer := RubbleField.DEBRIS_LAYER) -> void:
	for i in shapes.size():
		if buffers[i].is_empty():
			continue
		var multimesh := MultiMesh.new()
		multimesh.transform_format = MultiMesh.TRANSFORM_3D
		multimesh.use_custom_data = true
		multimesh.mesh = shapes[i]
		multimesh.instance_count = buffers[i].size() / 16
		multimesh.buffer = buffers[i]
		var node := MultiMeshInstance3D.new()
		node.name = "%s%s" % [label, i if shapes.size() > 1 else ""]
		node.set_meta(&"aaa_litter", true)
		node.multimesh = multimesh
		node.material_override = fill
		node.layers = layer
		node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		node.visibility_range_end = reach
		# The bags' simpler shapes cut across their folds: keep the full one longer.
		node.lod_bias = 4.0
		if layer == RubbleField.CRUMB_LAYER or (not flat_shadows and label in [&"Sheet", &"News", &"Card"]):
			node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(node)
		stats["triangles"] += multimesh.instance_count * (shapes[i] as Mesh).get_faces().size() / 3
		stats["multimeshes"] += 1
		_fingerprint = hash([_fingerprint, buffers[i]])


## The soft dark round the foot of a piece that stands up (rubble_contact.gdshader).
func _add_contact(place: Transform3D, box: AABB) -> void:
	var b := place.basis * Basis.from_scale(Vector3(box.size.x * 1.25, 1.0, box.size.z * 1.25))
	var at := place * (box.get_center() * Vector3(1.0, 0.0, 1.0)) + place.basis.y.normalized() * 0.002
	_contacts.append_array(PackedFloat32Array([b.x.x, b.y.x, b.z.x, at.x, b.x.y, b.y.y, b.z.y, at.y, b.x.z, b.y.z, b.z.z, at.z,
			1.0, 1.0, 1.0, 1.0]))


@warning_ignore("integer_division")
func _draw_contacts() -> void:
	if _contacts.is_empty():
		return
	var quad := PlaneMesh.new()
	quad.size = Vector2.ONE
	quad.material = ShaderMaterial.new()
	(quad.material as ShaderMaterial).shader = load(RubbleField.CONTACT_SHADER)
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_colors = true
	multimesh.mesh = quad
	multimesh.instance_count = _contacts.size() / 16
	multimesh.buffer = _contacts
	var node := MultiMeshInstance3D.new()
	node.name = "Contacts"
	node.set_meta(&"aaa_litter", true)
	node.multimesh = multimesh
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	node.visibility_range_end = draw_range
	add_child(node)
	stats["multimeshes"] += 1
	stats["triangles"] += 2 * multimesh.instance_count
