@tool
extends Node3D
## The steel of a collapse, for a rubble heap or bare ground: reinforcing bars torn out of the concrete, twisted angle
## sections and strips, and crumpled corrugated sheet. Lies on the heap named by `heap` (rubble_field.gd). Deterministic
## for a `seed`, generated when the scene loads as one mesh, nothing stored. It has no collision: the heap is solid
## already, and thin steel would snag a player.

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const Resting := preload("res://addons/aaa_rubble/resting.gd")
const SHADER := "res://addons/aaa_rubble/rubble_metal.gdshader"
## What a vertex belongs to, for the shader (COLOR.g).
enum Part { REBAR, SECTION, SHEET }
const PART_STEP := 0.25
const BAR_SIDES := 6
const BAR_STEPS := 18
const SECTION_STEPS := 20
## Corrugated sheet: wave length and depth (meters), points a wave, and meters between points along it.
const WAVE := 0.076
const WAVE_DEPTH := 0.011
const WAVE_POINTS := 5
const SHEET_STEP := 0.07
## How far the distant version may leave the line of a bar, section or sheet (meters): half a pixel at 20 m.
const FAR_TOLERANCE := 0.01

## The rubble field the steel lies on; this node must share its transform. Empty: a flat floor at Y = 0.
@export var heap: NodePath
@export var seed := 1
## Where the pieces fall (meters, X and Z, an ellipse's diameters).
@export var footprint := Vector2(4.0, 3.0)
## Walls and other limits, in this node's X and Z: nothing reaches past them.
@export var bounds := Rect2(-100.0, -100.0, 200.0, 200.0)
## Bunches of reinforcing bars standing out of the heap, and how many bars each has.
@export_range(0, 100) var rebar_bunches := 4
@export var rebar_per_bunch := Vector2i(2, 5)
@export var rebar_length := Vector2(0.4, 1.3)
@export var rebar_diameter := Vector2(0.01, 0.018)
## Twisted angle sections and flat strips.
@export_range(0, 100) var section_count := 4
@export var section_length := Vector2(0.8, 2.2)
@export var section_width := Vector2(0.035, 0.08)
@export_range(0, 100) var sheet_count := 2
@export var sheet_size := Vector2(0.5, 1.2)
## ShaderMaterial of rubble_metal.gdshader (paint colours, how far the rust has gone). Empty: the shader's defaults.
@export var material: Material
## 0 dry, 1 soaked, as on the heap.
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## From this distance (meters) bars have three sides, sections and sheets are thin and corrugations are zigzags: about a
## sixth of the triangles, still one draw call. 0: never.
@export_range(0.0, 200.0, 0.5, "or_greater") var far_range := 20.0
## Not drawn past this distance (meters). 0: always.
@export_range(0.0, 500.0, 0.5, "or_greater") var draw_range := 45.0

var stats: Dictionary = {}
var _resting: Resting
var _tool: SurfaceTool
var _far: SurfaceTool


func _ready() -> void:
	add_to_group(&"aaa_state")
	generate()


## Rebuilds the steel from the settings. Returns the stats also kept in `stats`.
func generate() -> Dictionary:
	for child in get_children():
		if child.has_meta(&"aaa_rubble"):
			remove_child(child)
			child.queue_free()
	_resting = Resting.new()
	_resting.heap = get_node_or_null(heap) if not heap.is_empty() else null
	_resting.footprint = footprint
	_resting.bounds = bounds
	_resting.sink = 0.02
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	stats = {"bars": 0, "sections": 0, "sheets": 0, "triangles": 0, "far_triangles": 0}
	_tool = SurfaceTool.new()
	_tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	_far = SurfaceTool.new()
	_far.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in rebar_bunches:
		_add_bunch(rng)
	for i in section_count:
		_add_section(rng)
	for i in sheet_count:
		_add_sheet(rng)
	if stats["bars"] + stats["sections"] + stats["sheets"] > 0:
		var fill := material
		if fill == null:
			fill = ShaderMaterial.new()
			(fill as ShaderMaterial).shader = load(SHADER)
		fill = RubbleField.wetted(fill, wetness)
		var near := _node("Steel", _tool.commit(), fill)
		if far_range > 0.0 and (draw_range <= 0.0 or far_range < draw_range):
			var far := _node("FarSteel", _far.commit(), fill)
			far.visibility_range_begin = far_range * (1.0 - RubbleField.FAR_FADE)
			RubbleField.fade_out(near, far_range)
	_tool = null
	_far = null
	return stats


func aaa_get_state() -> Dictionary:
	return {"metal_debris": {String(name): stats}}


func _node(node_name: String, mesh: ArrayMesh, fill: Material) -> MeshInstance3D:
	@warning_ignore("integer_division")
	stats["triangles" if node_name == "Steel" else "far_triangles"] = mesh.surface_get_array_len(0) / 3
	var node := MeshInstance3D.new()
	node.name = node_name
	node.set_meta(&"aaa_rubble", true)
	node.mesh = mesh
	node.material_override = fill
	node.layers = RubbleField.DEBRIS_LAYER
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	node.visibility_range_end = draw_range
	add_child(node)
	return node


## Bars that broke out of one lump: they leave it together, then each bends its own way.
func _add_bunch(rng: RandomNumberGenerator) -> void:
	var at := _resting.pick(rng)
	var root := Vector3(at.x, _resting.ground(at.x, at.y) - 0.08, at.y)
	var lean := rng.randf_range(0.5, 1.25)  # from upright, radians
	var common := Vector3(cos(at.z) * sin(lean), cos(lean), sin(at.z) * sin(lean))
	var side := common.cross(Vector3.UP).normalized()
	for i in rng.randi_range(rebar_per_bunch.x, rebar_per_bunch.y):
		var from := root + side * (rng.randf_range(-0.14, 0.14))
		for attempt in 6:
			var path := _bent_bar(rng, from, common, rng.randf_range(rebar_length.x, rebar_length.y))
			if _inside(path):
				_sweep(path, _circle(rng.randf_range(rebar_diameter.x, rebar_diameter.y) * 0.5), 0.0, 0.0, true,
						Color(rng.randf(), Part.REBAR * PART_STEP, 0.0), rng, PackedInt32Array([0, 2, 4, 0]))
				stats["bars"] += 1
				break


## A bar's line: straight pieces between one to three bends, as steel yields where it was pulled hardest.
func _bent_bar(rng: RandomNumberGenerator, from: Vector3, heading: Vector3, length: float) -> PackedVector3Array:
	var direction := (heading + 0.22 * _random_direction(rng)).normalized()
	var bends: Dictionary[int, Quaternion] = {}
	for i in rng.randi_range(1, 3):
		var axis := direction.cross(_random_direction(rng)).normalized()
		var where := rng.randi_range(3, BAR_STEPS - 3)
		var turn := Quaternion(axis, rng.randf_range(0.12, 0.45))
		for spread in 3:  # over three steps: a bend has a radius
			bends[where + spread] = turn
	var path := PackedVector3Array([from])
	var step := length / BAR_STEPS
	for i in BAR_STEPS:
		if bends.has(i):
			direction = (bends[i] * direction).normalized()
		var next := path[i] + direction * step
		var floor_height := _resting.ground(next.x, next.z) + 0.01
		if i > 5 and next.y < floor_height:  # lies along the heap where it comes down
			next.y = floor_height
			direction = (next - path[i]).normalized()
		path.append(next)
	return path


## An angle section or a flat strip, bowed and twisted along its length.
func _add_section(rng: RandomNumberGenerator) -> void:
	var length := rng.randf_range(section_length.x, section_length.y)
	var width := rng.randf_range(section_width.x, section_width.y)
	var rest := _resting.rest(rng, Vector3(length, width, width))
	if rest.basis.determinant() == 0.0:
		return
	var bow := Vector2(rng.randf_range(0.0, 0.12), rng.randf_range(-0.14, 0.14)) * length
	var kink := rng.randf_range(0.25, 0.75)
	var path := PackedVector3Array()
	for i in SECTION_STEPS + 1:
		var t := float(i) / SECTION_STEPS
		var bent := 1.0 - absf(t - kink) / (kink if t < kink else 1.0 - kink)  # 1 at the kink, 0 at the ends
		bent = lerpf(bent, sin(PI * t), 0.35)  # mostly one sharp kink
		path.append(rest * Vector3((t - 0.5) * length, bow.x * bent, bow.y * bent))
	if not _inside(path):
		return
	var thick := maxf(0.003, width * 0.09)
	var w := width * 0.5
	var outline := PackedVector2Array([Vector2(-w, -w), Vector2(w, -w), Vector2(w, thick - w), Vector2(thick - w, thick - w),
			Vector2(thick - w, w), Vector2(-w, w)])
	var far_strip := PackedInt32Array([5, 0, 1])  # the legs without their thickness
	if rng.randf() < 0.15:
		outline = PackedVector2Array([Vector2(-w, 0.0), Vector2(w, 0.0), Vector2(w, thick), Vector2(-w, thick)])
		far_strip = PackedInt32Array([0, 1])
	_sweep(path, outline, rng.randf_range(0.0, TAU), rng.randf_range(-1.6, 1.6), false,
			Color(rng.randf(), Part.SECTION * PART_STEP, _paint_index(rng)), rng, far_strip)
	stats["sections"] += 1


## A corrugated sheet: folded once, dented, its edge torn, draped over whatever stands up under it.
func _add_sheet(rng: RandomNumberGenerator) -> void:
	var length := rng.randf_range(sheet_size.x, sheet_size.y)
	var width := maxf(roundf(length * rng.randf_range(0.5, 0.8) / WAVE), 3.0) * WAVE
	var rest := _resting.rest(rng, Vector3(length, 0.02, width))
	if rest.basis.determinant() == 0.0:
		return
	var dents := FastNoiseLite.new()
	dents.seed = rng.randi()
	dents.frequency = 1.1
	dents.fractal_octaves = 2
	var fold_at := rng.randf_range(-0.25, 0.25) * length
	var fold_turn := rng.randf_range(-0.6, 0.6)
	var fold := rng.randf_range(0.5, 1.5)
	var rows := ceili(length / SHEET_STEP)
	var columns := roundi(width / WAVE) * WAVE_POINTS
	var points := PackedVector3Array()
	var uvs := PackedVector2Array()
	for row in rows + 1:
		for column in columns + 1:
			var flat := Vector2((float(row) / rows - 0.5) * length, (float(column) / columns - 0.5) * width)
			if row == 0 or row == rows:  # torn ends
				flat.x *= 1.0 - 0.18 * absf(dents.get_noise_2d(flat.y * 9.0, row))
			var past := maxf(flat.x - fold_at + flat.y * fold_turn, 0.0)
			# Steel sheet creases along straight lines: dents are the folds of a ridged noise, not swells.
			var dent := 1.0 - 2.0 * absf(dents.get_noise_2d(flat.x, flat.y * 0.6))
			var crushed := smoothstep(0.05, 0.0, absf(flat.x - fold_at + flat.y * fold_turn))  # the fold flattens the waves
			var lift := past * sin(fold) + 0.09 * dent * minf(length, 1.0)
			lift += WAVE_DEPTH * cos(TAU * flat.y / WAVE) * (1.0 - 0.8 * crushed)
			var place := rest * Vector3(flat.x - past * (1.0 - cos(fold)), lift, flat.y)
			place.y = maxf(place.y, _resting.ground(place.x, place.z) - 0.01)
			points.append(place)
			uvs.append(flat)
	if not _inside(points):
		return
	var tint := Color(rng.randf(), Part.SHEET * PART_STEP, _paint_index(rng))
	var normals := PackedVector3Array()
	normals.resize(points.size())
	var triangles := PackedInt32Array()
	for row in rows:
		for column in columns:
			var a := row * (columns + 1) + column
			var c := a + columns + 1
			triangles.append_array([a, c, c + 1, a, c + 1, a + 1])
	for i in range(0, triangles.size(), 3):
		var facet := (points[triangles[i + 2]] - points[triangles[i]]).cross(points[triangles[i + 1]] - points[triangles[i]])
		for k in 3:
			normals[triangles[i + k]] += facet
	for index in triangles:
		_add_vertex(_tool, points[index], normals[index].normalized(), uvs[index], tint)
	_add_far_sheet(points, uvs, columns, tint)
	stats["sheets"] += 1


## The sheet again from its crests and troughs alone, and from the rows its folds need. Its facets are shaded flat: they
## tilt about as much as the waves they stand for, which smooth normals would iron out.
func _add_far_sheet(points: PackedVector3Array, uvs: PackedVector2Array, columns: int, tint: Color) -> void:
	var across := PackedInt32Array()
	for column in columns + 1:
		if column % WAVE_POINTS == 0 or column % WAVE_POINTS == WAVE_POINTS / 2:
			across.append(column)
	var lines: Array[PackedVector3Array] = []
	for column in across:
		var line := PackedVector3Array()
		for at in range(column, points.size(), columns + 1):
			line.append(points[at])
		lines.append(line)
	var rows := _key_steps(lines)
	for i in rows.size() - 1:
		for k in across.size() - 1:
			var a := rows[i] * (columns + 1) + across[k]
			var b := rows[i] * (columns + 1) + across[k + 1]
			var c := rows[i + 1] * (columns + 1) + across[k + 1]
			var d := rows[i + 1] * (columns + 1) + across[k]
			var facet := (points[c] - points[a]).cross(points[d] - points[b]).normalized()
			if facet.dot((points[c] - points[a]).cross(points[d] - points[a])) < 0.0:
				facet = -facet
			for index: int in [a, d, c, a, c, b]:
				_add_vertex(_far, points[index], facet, uvs[index], tint)


## The steps that lines of equal length need so that none leaves its original by more than FAR_TOLERANCE, both ends
## included (Douglas-Peucker over all of them at once).
static func _key_steps(lines: Array[PackedVector3Array]) -> PackedInt32Array:
	var keys := PackedInt32Array([0, lines[0].size() - 1])
	var at := 0
	while at < keys.size() - 1:
		var worst := FAR_TOLERANCE
		var split := -1
		for step in range(keys[at] + 1, keys[at + 1]):
			for line in lines:
				var nearest := Geometry3D.get_closest_point_to_segment(line[step], line[keys[at]], line[keys[at + 1]])
				var off := nearest.distance_to(line[step])
				if off > worst:
					worst = off
					split = step
		if split < 0:
			at += 1
		else:
			keys.insert(at + 1, split)
	return keys


func _inside(points: PackedVector3Array) -> bool:
	for point in points:
		if not bounds.has_point(Vector2(point.x, point.z)):
			return false
	return true


## Which of the shader's two paints a piece has, as a colour channel.
func _paint_index(rng: RandomNumberGenerator) -> float:
	return float(rng.randi_range(0, 1))


static func _circle(radius: float) -> PackedVector2Array:
	var outline := PackedVector2Array()
	for i in BAR_SIDES:
		outline.append(Vector2.from_angle(TAU * i / BAR_SIDES) * radius)
	return outline


static func _random_direction(rng: RandomNumberGenerator) -> Vector3:
	return RubbleField._random_direction(rng)


## Carries a counterclockwise outline along a path, turned by `turn` and twisted by `twist` over its length (radians), with
## both ends closed. `is_round` shades it as a cylinder. The distant version joins only the outline points in `far_strip`,
## in order, and is open at its ends.
func _sweep(path: PackedVector3Array, outline: PackedVector2Array, turn: float, twist: float, is_round: bool, tint: Color,
		rng: RandomNumberGenerator, far_strip: PackedInt32Array) -> void:
	var count := outline.size()
	var rings: Array[PackedVector3Array] = []
	var middles := PackedVector3Array()
	var forward := (path[1] - path[0]).normalized()
	var side := forward.cross(Vector3.UP if absf(forward.y) < 0.9 else Vector3.RIGHT).normalized()
	var travelled := PackedFloat32Array()
	var length := 0.0
	for i in path.size():
		if i > 0:
			length += path[i].distance_to(path[i - 1])
		travelled.append(length)
		forward = (path[mini(i + 1, path.size() - 1)] - path[maxi(i - 1, 0)]).normalized()
		side = (side - forward * side.dot(forward)).normalized()  # carried along, so the outline does not spin by itself
		var up := side.cross(forward)
		var angle := turn + twist * smoothstep(0.1, 0.9, float(i) / (path.size() - 1))
		var ring := PackedVector3Array()
		for point in outline:
			var spun := point.rotated(angle)
			ring.append(path[i] + side * spun.x + up * spun.y)
		rings.append(ring)
		middles.append(path[i])
	var start := rng.randf() * 3.0
	for i in rings.size() - 1:
		var around := 0.0
		for k in count:
			var next := (k + 1) % count
			var across := outline[k].distance_to(outline[next])
			var corners: Array[Vector3] = [rings[i][k], rings[i][next], rings[i + 1][next], rings[i + 1][k]]
			var uvs: Array[Vector2] = [Vector2(travelled[i], around), Vector2(travelled[i], around + across),
					Vector2(travelled[i + 1], around + across), Vector2(travelled[i + 1], around)]
			var middle: Array[Vector3] = [middles[i], middles[i], middles[i + 1], middles[i + 1]]
			var facet := (corners[2] - corners[0]).cross(corners[1] - corners[0]).normalized()
			for index: int in [0, 1, 2, 0, 2, 3]:
				var normal := (corners[index] - middle[index]).normalized() if is_round else facet
				_add_vertex(_tool, corners[index], normal, uvs[index] + Vector2(start, 0.0), tint)
			around += across
	_add_far_sweep(rings, middles, travelled, outline, far_strip, is_round, start, tint)
	var fan := Geometry2D.triangulate_polygon(outline)
	for end in 2:
		var ring := rings[0] if end == 0 else rings[-1]
		var outward := (path[0] - path[1]).normalized() if end == 0 else (path[-1] - path[-2]).normalized()
		for i in range(0, fan.size(), 3):
			var a := ring[fan[i]]
			var b := ring[fan[i + 1]]
			var c := ring[fan[i + 2]]
			if (c - a).cross(b - a).dot(outward) < 0.0:
				var swap := b
				b = c
				c = swap
			for corner: Vector3 in [a, b, c]:
				_add_vertex(_tool, corner, outward, Vector2(start, 0.0), tint)


func _add_far_sweep(rings: Array[PackedVector3Array], middles: PackedVector3Array, travelled: PackedFloat32Array,
		outline: PackedVector2Array, strip: PackedInt32Array, is_round: bool, start: float, tint: Color) -> void:
	# A bar's three corners stand out so that it looks as wide as its six sides did.
	var grow := 2.0 / sqrt(3.0) if is_round else 1.0
	var lines: Array[PackedVector3Array] = []
	if is_round:
		lines.append(middles)
	else:
		for corner in strip:
			var line := PackedVector3Array()
			for ring in rings:
				line.append(ring[corner])
			lines.append(line)
	var keys := _key_steps(lines)
	for k in strip.size() - 1:
		var around := 0.0
		for i in strip[k]:
			around += outline[i].distance_to(outline[i + 1])
		var across := outline[strip[k]].distance_to(outline[strip[k + 1]])
		for i in keys.size() - 1:
			var a := keys[i]
			var b := keys[i + 1]
			var middle: Array[Vector3] = [middles[a], middles[a], middles[b], middles[b]]
			var corners: Array[Vector3] = [rings[a][strip[k]], rings[a][strip[k + 1]], rings[b][strip[k + 1]], rings[b][strip[k]]]
			for j in 4:
				corners[j] = middle[j] + (corners[j] - middle[j]) * grow
			var uvs: Array[Vector2] = [Vector2(travelled[a], around), Vector2(travelled[a], around + across),
					Vector2(travelled[b], around + across), Vector2(travelled[b], around)]
			var facet := (corners[2] - corners[0]).cross(corners[1] - corners[0]).normalized()
			for index: int in [0, 1, 2, 0, 2, 3]:
				var normal := (corners[index] - middle[index]).normalized() if is_round else facet
				_add_vertex(_far, corners[index], normal, uvs[index] + Vector2(start, 0.0), tint)


func _add_vertex(tool: SurfaceTool, at: Vector3, normal: Vector3, uv: Vector2, tint: Color) -> void:
	tool.set_normal(normal)
	tool.set_uv(uv)
	tool.set_uv2(Vector2(maxf(0.0, at.y - _resting.ground(at.x, at.z)), 0.0))
	tool.set_color(tint)
	tool.add_vertex(at)
