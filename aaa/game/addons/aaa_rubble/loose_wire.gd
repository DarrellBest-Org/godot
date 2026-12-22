@tool
extends Node3D
## Loose cable, tie wire and flexible conduit torn out of a building: lies over the heap named by `heap` (rubble_field.gd)
## or over a bare floor, still curled from the reel, each strand over the ones below it. Cables can also hang from points
## above (`hang_from`) or sag between two (`spans`). Deterministic for a `seed`, generated when the scene loads as one mesh
## (plus one for the dark under it), nothing stored. No collision: it would snag a player.

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const Resting := preload("res://addons/aaa_rubble/resting.gd")
const HeapTop := preload("res://addons/aaa_rubble/heap_top.gd")
const Settle := preload("res://addons/aaa_rubble/wire_settle.gd")
const SHADER := "res://addons/aaa_rubble/rubble_wire.gdshader"
const CONTACT_SHADER := "res://addons/aaa_rubble/rubble_contact.gdshader"
## What a vertex belongs to, for the shader (COLOR.g).
enum Part { JACKET, CORE, COPPER, WIRE, CONDUIT, INSIDE, CUT }
const PART_STEP := 0.125
enum Kind { CABLE, WIRE, CONDUIT }
## Sides of a tube. A 8 mm cable is 5 pixels wide at 1.5 m and 720p: past 8 sides its outline does not change.
const CABLE_SIDES := 8
const CONDUIT_SIDES := 12
const WIRE_SIDES := 5
const STRAND_SIDES := 3
## Meters between the points a strand is settled with, before the straight stretches are thinned out.
const CABLE_STEP := 0.008
const WIRE_STEP := 0.004
const ATTEMPTS := 24
## The tallest a strand may be lifted over others (meters); past it the strand is laid again elsewhere.
const HIGHEST_LIFT := 0.07
## The same on a heap, whose pieces it climbs as well.
const HIGHEST_CLIMB := 0.25
## How many lines are tried on a heap for the one that climbs least.
const CHOICES := 6

## The rubble field the strands lie on; this node must share its transform and come after it in the tree. Empty: a flat floor at Y = 0.
@export var heap: NodePath
## Banked soil (drift_bank.gd) the strands lie on where it covers the floor. It must come before this node in the tree.
@export var soil: NodePath
@export var seed := 1
## Where the strands start and stay about (meters, X and Z, an ellipse's diameters).
@export var footprint := Vector2(4.0, 3.0)
## Walls and other limits, in this node's X and Z: nothing reaches past them.
@export var bounds := Rect2(-100.0, -100.0, 200.0, 200.0)
@export_range(0, 100) var cable_count := 6
@export var cable_length := Vector2(1.2, 3.8)
## From 6.5 mm a cable has three cores in its jacket, below it one.
@export var cable_diameter := Vector2(0.004, 0.01)
## Radius of the turns a cable remembers from its reel (meters).
@export var coil_radius := Vector2(0.09, 0.24)
## Shares of black, grey and white jackets (normalized).
@export var jacket_shares := PackedFloat32Array([0.5, 0.28, 0.22])
## Share of cable ends that are stripped to the copper. The others are cut square.
@export_range(0.0, 1.0, 0.01) var stripped_share := 0.55
## Tangles of thin rusty tie wire, one length of wire each.
@export_range(0, 100) var tangle_count := 3
@export var wire_length := Vector2(1.5, 3.5)
@export var wire_diameter := Vector2(0.0012, 0.002)
@export var tangle_radius := Vector2(0.1, 0.2)
@export_range(0, 100) var conduit_count := 1
@export var conduit_length := Vector2(0.6, 1.8)
@export var conduit_diameter := Vector2(0.016, 0.022)
## Points above the floor, one cable hanging from each. One long enough reaches the floor and lies on along it; a shorter
## one dangles.
@export var hang_from := PackedVector3Array()
@export var hang_length := Vector2(2.0, 4.0)
## Cables sagging between two points: start and end of each, in turn. `span_slack` is how much longer than straight.
@export var spans := PackedVector3Array()
@export var span_slack := Vector2(0.02, 0.1)
## ShaderMaterial of rubble_wire.gdshader. Empty: the shader's defaults.
@export var material: Material
## 0 dry, 1 soaked, as on the heap.
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## How dark the floor is where a strand lies on it (flat ground only). 0: none, and one draw call less.
@export_range(0.0, 1.0, 0.01) var contact := 0.6
## Not drawn past this distance (meters). 0: always. Thin strands go earlier: see `min_pixels` in the shader.
@export_range(0.0, 500.0, 0.5, "or_greater") var draw_range := 35.0
## Off: the strands cast no shadow, which saves their triangles in every light's shadow pass. Leave it on where one hangs.
@export var shadows := true

var stats: Dictionary = {}
var _resting: Resting
var _settle: Settle
var _top: HeapTop
var _vertices: PackedVector3Array
var _normals: PackedVector3Array
var _uvs: PackedVector2Array
var _sizes: PackedVector2Array  # UV2: height over the ground, radius
var _colors: PackedColorArray
var _indices: PackedInt32Array


func _ready() -> void:
	add_to_group(&"aaa_state")
	generate()


## Rebuilds the strands from the settings. Returns the stats also kept in `stats`.
func generate() -> Dictionary:
	for child in get_children():
		if child.has_meta(&"aaa_rubble"):
			remove_child(child)
			child.queue_free()
	_resting = Resting.new()
	_resting.heap = get_node_or_null(heap) if not heap.is_empty() else null
	_resting.footprint = footprint
	_resting.bounds = bounds
	_settle = Settle.new()
	_top = HeapTop.new()
	_top.soil = get_node_or_null(soil) if not soil.is_empty() else null
	_top.frame = global_transform if is_inside_tree() else transform
	_top.read(_resting.heap)
	_settle.top = _top
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	stats = {"cables": 0, "tangles": 0, "conduits": 0, "hanging": 0, "stripped_ends": 0, "length": 0.0,
			"triangles": 0, "contact_triangles": 0}
	_vertices = PackedVector3Array()
	_normals = PackedVector3Array()
	_uvs = PackedVector2Array()
	_sizes = PackedVector2Array()
	_colors = PackedColorArray()
	_indices = PackedInt32Array()
	# Stiff things lie lowest, and what hangs came down last.
	for i in conduit_count:
		_add_conduit(rng)
	for i in cable_count:
		_add_cable(rng)
	for i in tangle_count:
		_add_tangle(rng)
	for anchor in hang_from:
		_add_hanging(rng, anchor)
	for i in range(0, spans.size() - 1, 2):
		_add_span(rng, spans[i], spans[i + 1])
	for strand in _settle.strands:
		stats["length"] += _length(strand["points"] as PackedVector3Array)
	if not _indices.is_empty():
		_add_nodes()
	return stats


func aaa_get_state() -> Dictionary:
	return {"loose_wire": {String(name): stats}}


## The strands as they lie, for checks: {points (this node's space), radius, kind (0 cable, 1 wire, 2 conduit)}.
func strands() -> Array[Dictionary]:
	return _settle.strands if _settle != null else ([] as Array[Dictionary])


func _add_nodes() -> void:
	var mesh := ArrayMesh.new()
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _vertices
	arrays[Mesh.ARRAY_NORMAL] = _normals
	arrays[Mesh.ARRAY_TEX_UV] = _uvs
	arrays[Mesh.ARRAY_TEX_UV2] = _sizes
	arrays[Mesh.ARRAY_COLOR] = _colors
	arrays[Mesh.ARRAY_INDEX] = _indices
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	@warning_ignore("integer_division")
	stats["triangles"] = _indices.size() / 3
	var fill := material
	if fill == null:
		fill = ShaderMaterial.new()
		(fill as ShaderMaterial).shader = load(SHADER)
	var strands_node := _node("Strands", mesh, RubbleField.wetted(fill, wetness))
	if not shadows:
		strands_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(strands_node)
	var dark := _contact_mesh() if contact > 0.0 else null
	if dark != null:
		var blot := ShaderMaterial.new()
		blot.shader = load(CONTACT_SHADER)
		blot.set_shader_parameter(&"strength", contact)
		var under := _node("Contacts", dark, blot)
		under.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		under.visibility_range_end = minf(draw_range, 15.0) if draw_range > 0.0 else 15.0
		add_child(under)


func _node(title: String, mesh: Mesh, fill: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.name = title
	node.set_meta(&"aaa_rubble", true)
	node.mesh = mesh
	node.material_override = fill
	node.layers = RubbleField.DEBRIS_LAYER
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	node.visibility_range_end = draw_range
	return node


func _add_cable(rng: RandomNumberGenerator) -> void:
	var radius := rng.randf_range(cable_diameter.x, cable_diameter.y) * 0.5
	var turn := rng.randf_range(coil_radius.x, coil_radius.y)
	for attempt in ATTEMPTS:
		var length := rng.randf_range(cable_length.x, cable_length.y) * (1.0 - 0.5 * attempt / ATTEMPTS)
		var turns := rng.randf_range(0.0, 2.2) if rng.randf() < 0.7 else 0.0
		var plan := _easiest(func() -> PackedVector2Array: return _curled_line(rng, _start(rng), length, CABLE_STEP, turn, turns), radius)
		if not _inside(plan, radius):
			continue
		var raise := _dug_in(plan, CABLE_STEP, radius)
		_lift_tip(rng, raise, CABLE_STEP, radius * rng.randf_range(0.0, 2.5))
		var path := _settle.settle(plan, radius, CABLE_STEP, raise, 0.05 + radius * 12.0)
		if _settle.highest_lift > (HIGHEST_LIFT if _resting.heap == null else HIGHEST_CLIMB):
			continue
		_finish_cable(rng, path, radius)
		stats["cables"] += 1
		return


func _add_conduit(rng: RandomNumberGenerator) -> void:
	var radius := rng.randf_range(conduit_diameter.x, conduit_diameter.y) * 0.5
	for attempt in ATTEMPTS:
		var length := rng.randf_range(conduit_length.x, conduit_length.y) * (1.0 - 0.5 * attempt / ATTEMPTS)
		var turn := rng.randf_range(0.3, 0.6)
		var plan := _easiest(func() -> PackedVector2Array: return _curled_line(rng, _start(rng), length, CABLE_STEP, turn, 0.0), radius)
		if not _inside(plan, radius):
			continue
		var raise := _dug_in(plan, CABLE_STEP, radius)
		var path := _settle.settle(plan, radius, CABLE_STEP, raise, 0.2)
		if _settle.highest_lift > (HIGHEST_LIFT if _resting.heap == null else HIGHEST_CLIMB):
			continue
		path = Settle.thinned(path, radius * 0.08)
		_settle.lay(path, radius, Kind.CONDUIT)
		var tint := Color(rng.randf(), Part.CONDUIT * PART_STEP, 0.0)
		_tube(path, radius, CONDUIT_SIDES, tint)
		# Hollow: the wall turns in at each end and runs a hand's width inside, with wires still in one of them.
		for at_end: bool in [false, true]:
			var mouth := path.duplicate()
			if at_end:
				mouth.reverse()
			var into := (mouth[1] - mouth[0]).normalized()
			_annulus(mouth[0], into, radius, radius * 0.84, tint)
			_tube(PackedVector3Array([mouth[0], mouth[0] + into * radius * 5.0]), radius * 0.84, CONDUIT_SIDES,
					Color(tint.r, Part.INSIDE * PART_STEP, 0.0), true)
			if at_end:
				_splay(rng, mouth[0] + into * radius * 3.0, -into, radius * 0.4, 0.0017, rng.randf_range(0.08, 0.2))
		stats["conduits"] += 1
		return


## One length of soft iron wire, balled up: turns of every size, kinks, and arcs that stand off the floor.
func _add_tangle(rng: RandomNumberGenerator) -> void:
	var radius := rng.randf_range(wire_diameter.x, wire_diameter.y) * 0.5
	for attempt in ATTEMPTS:
		var length := rng.randf_range(wire_length.x, wire_length.y) * (1.0 - 0.5 * attempt / ATTEMPTS)
		var plan := _easiest(func() -> PackedVector2Array: return _tangled_line(rng, length), radius)
		if not _inside(plan, radius):
			continue
		var raise := PackedFloat32Array()
		raise.resize(plan.size())
		var foot := 0
		while foot < plan.size() - 1:  # it springs from foot to foot
			var arc := rng.randi_range(20, 60)
			var spring := arc * WIRE_STEP * rng.randf_range(0.0, 0.12)
			for i in range(foot, mini(foot + arc, plan.size())):
				raise[i] = spring * pow(sin(PI * float(i - foot) / arc), 2.0)
			foot += arc
		var path := _settle.settle(plan, radius, WIRE_STEP, raise, 0.06)
		if _settle.highest_lift > (HIGHEST_LIFT if _resting.heap == null else HIGHEST_CLIMB):
			continue
		path = Settle.thinned(path, radius * 0.3)
		_settle.lay(path, radius, Kind.WIRE)
		var tint := Color(rng.randf(), Part.WIRE * PART_STEP, 0.0)
		_tube(path, radius, WIRE_SIDES, tint)
		_cap(path[0], path[0] - path[1], radius, WIRE_SIDES, tint)
		_cap(path[-1], path[-1] - path[-2], radius, WIRE_SIDES, tint)
		stats["tangles"] += 1
		return


## A cable from a point above: a chain curve down to where it touches, then on along the floor; or, too short for that,
## straight down with its end curling as on the reel.
func _add_hanging(rng: RandomNumberGenerator, anchor: Vector3) -> void:
	var radius := rng.randf_range(cable_diameter.x, cable_diameter.y) * 0.5
	var turn := rng.randf_range(coil_radius.x, coil_radius.y)
	for attempt in ATTEMPTS:
		var length := rng.randf_range(hang_length.x, hang_length.y)
		var heading := rng.randf() * TAU
		var away := Vector2.from_angle(heading)
		var top := Vector2(anchor.x, anchor.z)
		var drop := anchor.y - _top.at(top.x, top.y) - radius
		var path: PackedVector3Array
		if drop < 0.05:
			return
		if length < drop * 1.03 + 0.12:
			path = _dangling(rng, anchor, minf(length, drop - 0.02), away, turn)
			if not _inside(_flat(path), radius):
				continue
		else:
			var offset := clampf(drop * rng.randf_range(0.13, 0.28), 0.05, 0.8)
			var touch := top + away * offset
			var floor_height := _top.at(touch.x, touch.y) + radius
			drop = anchor.y - floor_height
			if drop < 0.05:
				continue
			var a := _chain(offset, drop)
			var hung := a * sinh(offset / a)
			var lying := _curled_line(rng, Vector3(touch.x, touch.y, heading), maxf(length - hung, 0.15), CABLE_STEP, turn,
					rng.randf_range(0.0, 1.6))
			lying.reverse()  # from the loose end to the anchor: what hangs is above what lies
			var plan := lying
			var raise := PackedFloat32Array()
			raise.resize(plan.size())
			_lift_tip(rng, raise, CABLE_STEP, radius * rng.randf_range(0.0, 2.5), false)
			var held := PackedFloat32Array()
			held.resize(plan.size())
			held.fill(-INF)
			var sway := rng.randf_range(0.002, 0.008)
			var wave := rng.randf_range(4.0, 8.0)
			var steps := ceili(hung / CABLE_STEP)
			for i in range(1, steps + 1):
				var x := a * asinh(hung * i / steps / a)
				var out := float(i) / steps
				var at := touch - away * x + away.orthogonal() * sway * sin(hung * out * wave) * sin(PI * out)
				plan.append(at)
				raise.append(0.0)
				held.append(floor_height + a * (cosh(x / a) - 1.0))
			if not _inside(plan, radius):
				continue
			path = _settle.settle(plan, radius, CABLE_STEP, raise, 0.05 + radius * 12.0, held)
			if _settle.highest_lift > (HIGHEST_LIFT if _resting.heap == null else HIGHEST_CLIMB):
				continue
			path.reverse()
		_finish_cable(rng, path, radius, true)
		stats["hanging"] += 1
		return


func _add_span(rng: RandomNumberGenerator, from: Vector3, to: Vector3) -> void:
	var radius := rng.randf_range(cable_diameter.x, cable_diameter.y) * 0.5
	var across := maxf(Vector2(to.x - from.x, to.z - from.z).length(), 0.01)
	var rise := to.y - from.y
	var length := from.distance_to(to) * (1.0 + rng.randf_range(span_slack.x, span_slack.y))
	var flat := sqrt(maxf(length * length - rise * rise, across * across * 1.0002))
	var low := across / 40.0
	var high := across * 200.0
	for i in 60:
		var middle := (low + high) * 0.5
		if 2.0 * middle * sinh(across / (2.0 * middle)) > flat:
			low = middle
		else:
			high = middle
	var a := (low + high) * 0.5
	var lowest := across * 0.5 - a * asinh(rise / (2.0 * a * sinh(across / (2.0 * a))))
	var plan := PackedVector2Array()
	var held := PackedFloat32Array()
	var count := ceili(length / CABLE_STEP)
	for i in count + 1:
		var x := a * asinh(lerpf(sinh(-lowest / a), sinh((across - lowest) / a), float(i) / count))
		var out := (x + lowest) / across
		var at := Vector2(from.x, from.z).lerp(Vector2(to.x, to.z), out)
		plan.append(at)
		held.append(from.y + a * (cosh(x / a) - cosh(lowest / a)))
	if not _inside(plan, radius):
		return
	var raise := PackedFloat32Array()
	raise.resize(plan.size())
	_finish_cable(rng, _settle.settle(plan, radius, CABLE_STEP, raise, 0.05 + radius * 12.0, held), radius, true, true)
	stats["hanging"] += 1


## Draws a settled cable: jacket, and at each free end the bare cores or a square cut.
func _finish_cable(rng: RandomNumberGenerator, path: PackedVector3Array, radius: float, start_held := false, end_held := false) -> void:
	path = Settle.thinned(path, radius * 0.08)
	_settle.lay(path, radius, Kind.CABLE)
	var cored := radius >= 0.00325
	var tint := Color(rng.randf(), Part.JACKET * PART_STEP, _jacket(rng))
	_tube(path, radius, CABLE_SIDES, tint)
	for at_end: bool in [false, true]:
		var tip := path[-1] if at_end else path[0]
		var out := (path[-1] - path[-2] if at_end else path[0] - path[1]).normalized()
		_cap(tip, out, radius, CABLE_SIDES, Color(tint.r, Part.CUT * PART_STEP, tint.b, 1.0 if cored else 0.0))
		if (end_held if at_end else start_held) or rng.randf() >= stripped_share:
			continue
		stats["stripped_ends"] += 1
		if cored:
			_splay(rng, tip - out * radius, out, radius * 0.46, radius * 0.4, rng.randf_range(0.02, 0.06))
		else:
			_strands(rng, tip - out * 0.001, out, radius * 0.5, rng.randf_range(0.008, 0.022))


## Three insulated cores spreading out of a mouth, each with bare copper at its tip.
func _splay(rng: RandomNumberGenerator, from: Vector3, out: Vector3, ring: float, radius: float, length: float) -> void:
	var side := _across(out)
	var up := side.cross(out)
	var first := rng.randf() * TAU
	for core in 3:
		var around := first + TAU * core / 3.0
		var apart := side * cos(around) + up * sin(around)
		var path := PackedVector3Array([from + apart * ring])
		var own := length * rng.randf_range(0.7, 1.2)
		var bend := (apart + 0.7 * RubbleField._random_direction(rng)) * rng.randf_range(0.3, 1.0)
		for i in 8:
			var t := (i + 1) / 8.0
			var next := path[i] + (out + bend * t * t * 1.3).normalized() * own / 8.0
			next.y = maxf(next.y, _top.at(next.x, next.z) + radius)
			path.append(next)
		var tint := Color(rng.randf(), Part.CORE * PART_STEP, core * 0.4)
		_tube(path, radius, WIRE_SIDES + 1, tint)
		_cap(path[-1], path[-1] - path[-2], radius, WIRE_SIDES + 1, Color(tint.r, Part.CORE * PART_STEP, tint.b))
		_strands(rng, path[-1], path[-1] - path[-2], radius * 0.62, rng.randf_range(0.006, 0.014))


## The bare end of a conductor: fine copper strands, combed out of line.
func _strands(rng: RandomNumberGenerator, from: Vector3, out: Vector3, ring: float, length: float) -> void:
	out = out.normalized()
	var side := _across(out)
	var up := side.cross(out)
	var fray := rng.randf_range(0.1, 0.5)
	for i in 7:
		var apart := Vector3.ZERO
		if i > 0:
			apart = side * cos(TAU * i / 6.0) + up * sin(TAU * i / 6.0)
		var root := from + apart * ring * 0.66
		var lean := out + fray * (apart * 0.5 + 0.5 * RubbleField._random_direction(rng))
		var bent := lean + fray * 0.9 * RubbleField._random_direction(rng)
		var path := PackedVector3Array([root, root + lean.normalized() * length * 0.55])
		path.append(path[1] + bent.normalized() * length * rng.randf_range(0.3, 0.5))
		for k in range(1, 3):
			path[k].y = maxf(path[k].y, _top.at(path[k].x, path[k].z) + ring * 0.33)
		_tube(path, ring * 0.36, STRAND_SIDES, Color(rng.randf(), Part.COPPER * PART_STEP, 0.0))


## On a heap, the line out of several that climbs least over its pieces and stays inside the limits; on a floor, the first.
func _easiest(draw: Callable, radius: float) -> PackedVector2Array:
	var best: PackedVector2Array = draw.call()
	if _resting.heap == null:
		return best
	var least := _settle.climb(best) if _inside(best, radius) else INF
	for i in CHOICES - 1:
		var other: PackedVector2Array = draw.call()
		var climb := _settle.climb(other) if _inside(other, radius) else INF
		if climb < least:
			best = other
			least = climb
	return best


## Where a strand starts (X, Z) and which way it heads (radians). On a heap: near its middle, heading out and down.
func _start(rng: RandomNumberGenerator) -> Vector3:
	var at := _resting.pick(rng)
	if _resting.heap == null:
		return Vector3(at.x, at.y, rng.randf() * TAU)
	return Vector3(at.x * 0.7, at.y * 0.7, at.z + rng.randf_range(-0.9, 0.9))


## A line on the plan of something that came off a reel: a slack run that never quite straightens, wound `turns` times
## round somewhere along it, kept about the footprint and off the limits.
func _curled_line(rng: RandomNumberGenerator, start: Vector3, length: float, step: float, turn: float, turns: float) -> PackedVector2Array:
	var slack := FastNoiseLite.new()
	slack.seed = rng.randi()
	slack.frequency = 1.0
	slack.fractal_octaves = 2
	var hand := 1.0 if rng.randf() < 0.5 else -1.0
	var wound := minf(turns * TAU * turn, length * 0.75)
	var from := rng.randf_range(0.0, length - wound)
	var at := Vector2(start.x, start.y)
	var heading := start.z
	var line := PackedVector2Array([at])
	for i in ceili(length / step):
		var s := i * step
		var coiled := smoothstep(from - 0.1, from + 0.1, s) * smoothstep(from + wound + 0.1, from + wound - 0.1, s) if wound > 0.0 else 0.0
		var loose := slack.get_noise_1d(s * 1.6) * 2.2 + 0.18 * hand
		# No two turns are the same size or lie on one middle.
		var bend := lerpf(loose, hand * (1.0 + 1.1 * slack.get_noise_1d(s * 0.9 + 50.0)), coiled) / turn
		bend = lerpf(bend, _homeward(at, heading) / turn, _straying(at, heading))
		heading += clampf(bend, -1.0 / 0.05, 1.0 / 0.05) * step
		at += Vector2.from_angle(heading) * step
		line.append(at)
	return line


func _tangled_line(rng: RandomNumberGenerator, length: float) -> PackedVector2Array:
	var start := _start(rng)
	var middle := Vector2(start.x, start.y)
	var size := rng.randf_range(tangle_radius.x, tangle_radius.y)
	var bends := FastNoiseLite.new()
	bends.seed = rng.randi()
	bends.frequency = 1.0
	var at := middle + Vector2.from_angle(start.z) * size * 0.5
	var heading := start.z + PI * 0.5
	var line := PackedVector2Array([at])
	var kink := rng.randi_range(30, 120)
	for i in ceili(length / WIRE_STEP):
		var bend := (1.0 + 1.6 * bends.get_noise_1d(i * WIRE_STEP * 3.0)) / (size * 0.62)
		var out := at - middle
		if out.length() > size:  # turned back into the ball
			bend += 9.0 * signf(Vector2.from_angle(heading).cross(-out)) * smoothstep(size, size * 1.5, out.length())
		if i == kink:
			heading += rng.randf_range(-1.1, 1.1)
			kink += rng.randi_range(50, 180)
		heading += bend * WIRE_STEP
		at += Vector2.from_angle(heading) * WIRE_STEP
		line.append(at)
	return line


## 0 to 1: how much a line must turn back, from where it is (outside the footprint) and where it heads (over a limit).
func _straying(at: Vector2, heading: float) -> float:
	var out := (at / (footprint * 0.5).maxf(0.05)).length()
	var ahead := at + Vector2.from_angle(heading) * 0.3
	if not bounds.grow(-0.02).has_point(ahead):
		return 1.0
	return smoothstep(1.0, 1.3, out) * 0.8


func _homeward(at: Vector2, heading: float) -> float:
	return clampf(Vector2.from_angle(heading).angle_to(-at) * 1.5, -1.3, 1.3)


## A strand out of a heap starts inside it.
func _dug_in(plan: PackedVector2Array, step: float, radius: float) -> PackedFloat32Array:
	var raise := PackedFloat32Array()
	raise.resize(plan.size())
	var depth := minf(_resting.ground(plan[0].x, plan[0].y) * 0.5, 0.08 + radius)
	for i in mini(plan.size(), ceili(Settle.ROOT / step)):
		raise[i] = -depth * (1.0 - smoothstep(0.0, Settle.ROOT, i * step))
	return raise


## The last hand's width of a cable stands a little off the floor.
func _lift_tip(_rng: RandomNumberGenerator, raise: PackedFloat32Array, step: float, height: float, at_end := true) -> void:
	for i in mini(raise.size(), ceili(0.09 / step)):
		raise[raise.size() - 1 - i if at_end else i] += height * pow(1.0 - i * step / 0.09, 2.0)


func _dangling(rng: RandomNumberGenerator, anchor: Vector3, length: float, away: Vector2, turn: float) -> PackedVector3Array:
	var path := PackedVector3Array([Vector3.ZERO])
	var angle := 0.0
	var count := ceili(length / CABLE_STEP)
	var middle := Vector3.ZERO
	var wave := rng.randf_range(7.0, 12.0)
	for i in count:
		var left := length - i * CABLE_STEP  # the weight below pulls the curl out, so it shows near the end
		angle += CABLE_STEP / turn * exp(-left / 0.22)
		var sway := 0.05 * sin(i * CABLE_STEP * wave) * minf(1.0, 0.25 / maxf(left, 0.05))
		var direction := Vector3(away.x * sin(angle) - away.y * sway, -cos(angle), away.y * sin(angle) + away.x * sway).normalized()
		path.append(path[i] + direction * length / count)
		middle += path[i + 1] / count
	# It hangs with its weight under the anchor.
	var plumb := Quaternion(middle.normalized(), Vector3.DOWN)
	for i in path.size():
		path[i] = anchor + plumb * path[i]
	return path


## The size of the chain curve that rises `drop` over `offset` from its lowest point.
static func _chain(offset: float, drop: float) -> float:
	var low := offset / 30.0
	var high := maxf(offset * offset / drop, offset) * 10.0
	for i in 60:
		var middle := (low + high) * 0.5
		if middle * (cosh(offset / middle) - 1.0) > drop:
			low = middle
		else:
			high = middle
	return (low + high) * 0.5


func _inside(plan: PackedVector2Array, radius: float) -> bool:
	var limits := bounds.grow(-radius)
	for point in plan:
		if not limits.has_point(point):
			return false
	return true


static func _flat(path: PackedVector3Array) -> PackedVector2Array:
	var plan := PackedVector2Array()
	for point in path:
		plan.append(Vector2(point.x, point.z))
	return plan


static func _length(path: PackedVector3Array) -> float:
	var length := 0.0
	for i in path.size() - 1:
		length += path[i].distance_to(path[i + 1])
	return length


## Which jacket a cable has, as a colour channel: 0 black, 0.4 grey, 0.8 white.
func _jacket(rng: RandomNumberGenerator) -> float:
	var total := 0.0
	for share in jacket_shares:
		total += share
	var pick := rng.randf() * total
	for i in jacket_shares.size():
		pick -= jacket_shares[i]
		if pick < 0.0:
			return i * 0.4
	return 0.0


static func _across(direction: Vector3) -> Vector3:
	return direction.cross(Vector3.UP if absf(direction.normalized().y) < 0.9 else Vector3.RIGHT).normalized()


## A round tube along a path. COLOR.a is how tight it bends there (1: a radius of 8 cm). `inward`: seen from inside.
func _tube(path: PackedVector3Array, radius: float, sides: int, tint: Color, inward := false) -> void:
	var side := _across(path[1] - path[0])
	var along := tint.r * 3.0
	var first := _vertices.size()
	var last := path.size() - 1
	for i in path.size():
		var back := (path[i] - path[maxi(i - 1, 0)]).normalized()
		var on := (path[mini(i + 1, last)] - path[i]).normalized()
		var forward := (back + on).normalized()
		side = (side - forward * side.dot(forward)).normalized()  # carried along, so the tube does not spin by itself
		var up := side.cross(forward)
		if i > 0:
			along += path[i].distance_to(path[i - 1])
		if i > 0 and i < last:
			tint.a = clampf(back.angle_to(on) / maxf((path[i + 1] - path[i - 1]).length() * 0.5, 0.001) * 0.08, 0.0, 1.0)
		else:
			tint.a = 0.0
		var ground := _resting.ground(path[i].x, path[i].z)
		for k in sides + 1:
			var normal := side.rotated(forward, TAU * (k % sides) / sides)
			var at := path[i] + normal * radius
			_vertices.append(at)
			_normals.append(-normal if inward else normal)
			_uvs.append(Vector2(along, float(k) / sides))
			_sizes.append(Vector2(maxf(at.y - ground, 0.0), radius))
			_colors.append(tint)
	for i in last:
		for k in sides:
			var a := first + i * (sides + 1) + k
			var b := a + sides + 1
			_indices.append_array([a, a + 1, b, a + 1, b + 1, b] if inward else [a, b, a + 1, a + 1, b, b + 1])


## A flat end. UV is the place on it, -1 to 1.
func _cap(at: Vector3, out: Vector3, radius: float, sides: int, tint: Color) -> void:
	out = out.normalized()
	var side := _across(out)
	var first := _vertices.size()
	var height := maxf(at.y - _resting.ground(at.x, at.z), 0.0)
	for k in sides:
		var round_it := Vector2.from_angle(TAU * k / sides)
		_vertices.append(at + side.rotated(out, TAU * k / sides) * radius)
		_normals.append(out)
		_uvs.append(round_it)
		_sizes.append(Vector2(height, radius))
		_colors.append(tint)
	for k in range(1, sides - 1):
		_indices.append_array([first, first + k + 1, first + k])


func _annulus(at: Vector3, into: Vector3, outer: float, inner: float, tint: Color) -> void:
	var side := _across(into)
	var first := _vertices.size()
	for k in CONDUIT_SIDES + 1:
		var normal := side.rotated(into, TAU * (k % CONDUIT_SIDES) / CONDUIT_SIDES)
		for radius: float in [outer, inner]:
			var point := at + normal * radius
			_vertices.append(point)
			_normals.append(-into)
			_uvs.append(Vector2(tint.r * 3.0, float(k) / CONDUIT_SIDES))
			_sizes.append(Vector2(maxf(point.y - _resting.ground(point.x, point.z), 0.0), radius))
			_colors.append(tint)
	for k in CONDUIT_SIDES:
		var a := first + k * 2
		_indices.append_array([a, a + 2, a + 1, a + 2, a + 3, a + 1])


## A soft dark ribbon on flat ground under what lies on it. Thin strands cast hardly any shadow, and without it they seem to
## float. Null when nothing lies flat.
func _contact_mesh() -> ArrayMesh:
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	var count := 0
	for strand in _settle.strands:
		var path: PackedVector3Array = strand["points"]
		var radius: float = strand["radius"]
		var half := radius * 2.0 + 0.0015
		var before := {}
		for i in path.size():
			var ground := _top.at(path[i].x, path[i].z)
			var forward := (path[mini(i + 1, path.size() - 1)] - path[maxi(i - 1, 0)]) * Vector3(1.0, 0.0, 1.0)
			var gap := path[i].y - radius - ground
			var dark := 1.0 - smoothstep(0.0, radius * 3.0 + 0.004, gap)
			if ground > 0.003 or forward.length() < 0.0001:
				dark = 0.0
			if i == 0 or i == path.size() - 1:
				dark *= 0.25
			var side := forward.normalized().cross(Vector3.UP) * half
			var here := {"left": Vector3(path[i].x, ground + 0.0015, path[i].z) - side,
					"right": Vector3(path[i].x, ground + 0.0015, path[i].z) + side, "dark": dark}
			if i > 0 and (dark > 0.0 or float(before["dark"]) > 0.0):
				for corner: Array in [[before, "left"], [here, "left"], [here, "right"], [before, "left"], [here, "right"], [before, "right"]]:
					var from: Dictionary = corner[0]
					tool.set_color(Color(1.0, 1.0, 1.0, float(from["dark"])))
					tool.set_uv(Vector2(0.5, 0.0 if corner[1] == "left" else 1.0))
					tool.set_normal(Vector3.UP)
					tool.add_vertex(from[corner[1]] as Vector3)
				count += 2
			before = here
	stats["contact_triangles"] = count
	return tool.commit() if count > 0 else null
