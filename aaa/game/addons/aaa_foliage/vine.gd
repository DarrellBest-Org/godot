@tool
class_name AaaVine
extends Node3D
## Climbing plants that grow over whatever is there. Shoots leave a crack or an opening (`sources`) and creep over
## the scene's real faces: they hug the surface, turn inner corners, wrap round edges, and where there is nothing to
## hold they let go and hang under their own weight until they touch something again. Leaves shingle over the stems
## with their tips down, turn toward the light, are lighter at the young end, and yellow, brown and drop by strand.
##
## `grow(root)` does the growing once, in a build step, and stores it in `growth` (save it as a .res); loading a scene
## only fills MultiMeshes. The same seed over the same scene gives the same plant. Works for ivy, creeper, wild grape or
## any other climber: give it another leaf atlas (`aaa leaf-atlas`) and habit.

const LEAF_SHADER := "res://addons/aaa_foliage/shaders/leaf.gdshader"
const CONTACT_SHADER := "res://addons/aaa_foliage/shaders/contact.gdshader"
const STRIDE := AaaCoverData.STRIDE
## Leaves kept at a lower density grow by density ^ -this; 0.5 would keep the whole leaf area.
const THINNED_GROWTH := 0.35
const STEP := 0.05
const CHUNK := 2.5
const LEAF_VARIANTS := 4
const SIDES := 4
## Steps between a stem's rings.
const RING := 2
const MAX_STEPS := 60000

@export var vine_seed := 1
## Where shoots come in, in this node's space. Each a Dictionary from `source()`.
@export var sources: Array[Dictionary] = []
## Direction the light comes from (this node's space): leaves turn toward it.
@export var to_light := Vector3(0.0, 0.5, 0.85)

@export_group("Habit")
## How far a shoot stands off the face it holds, in metres.
@export var stand_off := 0.012
## Chance of a side shoot per metre of stem.
@export_range(0.0, 6.0) var branching := 1.5
## How much a shoot wanders.
@export_range(0.0, 1.0) var wander := 0.26
## How quickly a loose shoot bends to its own weight.
@export_range(0.0, 1.0) var weight := 0.16

@export_group("Leaves")
@export var leaf_albedo: Texture2D
@export var leaf_normal: Texture2D
## Atlas cells: rows run from healthy (top) to dead (bottom).
@export var leaf_grid := Vector2i(4, 4)
@export var leaf_length := Vector2(0.065, 0.145)
## Leaves per metre of stem.
@export_range(0.0, 80.0) var leaves_per_metre := 32.0
## Share of strands that are dying.
@export_range(0.0, 1.0) var dying := 0.18
@export var leaf_tint := Color(0.47, 0.54, 0.39)
@export_range(0.0, 4.0) var transmission := 1.9
@export var wind_amplitude := 0.006

@export_group("Stems")
@export var bark_albedo: Texture2D

@export_group("")
@export_range(5.0, 300.0) var visible_to := 80.0
## Layers the plant draws on. Take one out of a decal's cull mask to keep a wall's paint off the leaves over it.
@export_flags_3d_render var render_layers := 1
@export var growth: AaaCoverData:
	set(value):
		growth = value
		_show()

var _probe: AaaSurfaceProbe
var _to_world := Transform3D.IDENTITY
var _batches := {}
var _tubes := {}


## Shoots from one opening: `at` (this node's space), `heading` they set off in, how many, the length in metres of
## the shortest and longest, the radius they start within, and the share that hang loose from the start.
static func source(at: Vector3, heading: Vector3, shoots: int, reach: Vector2, spread: float = 0.15,
		loose: float = 0.0) -> Dictionary:
	return {"at": at, "heading": heading.normalized(), "shoots": shoots, "reach": reach, "spread": spread, "loose": loose}

var _shown_density := -1.0


func _ready() -> void:
	add_to_group(AaaQuality.QUALITY_GROUP)
	_show()


## AaaQuality calls this when a preset is applied.
func quality_changed() -> void:
	if _shown_density != AaaQuality.value("foliage_density"):
		_show()


## What the stored growth holds.
func counts() -> Dictionary:
	var out := {"leaves": 0, "contacts": 0, "stems": 0}
	if growth == null:
		return out
	for i in growth.keys.size():
		out["leaves" if growth.keys[i].begins_with("leaf") else "contacts"] += growth.buffers[i].size() / STRIDE
	out["stems"] = growth.film.size()
	return out


# --- growing ----------------------------------------------------------------------------------------------------


func grow(root: Node, probe: AaaSurfaceProbe = null) -> void:
	_probe = probe if probe != null else AaaSurfaceProbe.from_scene(root)
	_to_world = Transform3D.IDENTITY
	var at: Node = self
	while at != null and at != root.get_parent():
		if at is Node3D:
			_to_world = (at as Node3D).transform * _to_world
		at = at.get_parent()
	_batches = {}
	_tubes = {}
	var steps := 0
	for s in sources.size():
		var rng := RandomNumberGenerator.new()
		rng.seed = hash([vine_seed, s])
		var entry := sources[s]
		var pending: Array[Dictionary] = []
		for i: int in entry["shoots"]:
			pending.append(_seedling(rng, entry))
		while not pending.is_empty() and steps < MAX_STEPS:
			var shoot: Dictionary = pending.pop_front()
			var path := _creep(rng, shoot, pending)
			steps += path.size()
			if path.size() > 2:
				_dress(rng, path, shoot)
	if steps >= MAX_STEPS:
		push_warning("%s: stopped at %d steps; fewer shoots or shorter reach" % [name, MAX_STEPS])
	var data := AaaCoverData.new()
	for key: String in _batches:
		data.keys.append(key)
		data.buffers.append(_batches[key])
	for key: String in _tubes:
		var tool: SurfaceTool = _tubes[key]
		tool.index()
		data.film.append(tool.commit())
	_batches = {}
	_tubes = {}
	_probe = null
	growth = data


func _seedling(rng: RandomNumberGenerator, entry: Dictionary) -> Dictionary:
	var spread: float = entry["spread"]
	var heading := _to_world.basis * (entry["heading"] as Vector3)
	var at := _to_world * (entry["at"] as Vector3)
	var offset := _ball(rng) * spread
	# Never start behind a face: stop short of what lies between the opening and the spot.
	var between := _probe.hit(at, at + offset)
	at = at + offset if between.is_empty() else (between["position"] as Vector3) + (between["normal"] as Vector3) * stand_off
	var reach: Vector2 = entry["reach"]
	# Most shoots stay short, a few run far.
	var length := lerpf(reach.x, reach.y, pow(rng.randf(), 1.8))
	return {"at": at, "heading": (heading + _ball(rng) * 0.5).normalized(), "aim": heading.normalized(), "length": length,
			"loose": rng.randf() < float(entry["loose"]), "health": _health(rng), "normal": Vector3.ZERO, "order": 0}


## 1 vigorous .. 0 dead; a strand's leaves share it.
func _health(rng: RandomNumberGenerator) -> float:
	return rng.randf_range(0.0, 0.45) if rng.randf() < dying else rng.randf_range(0.65, 1.0)


## Walks one shoot. Each point: [position, normal of the face it holds or ZERO, heading].
func _creep(rng: RandomNumberGenerator, shoot: Dictionary, pending: Array[Dictionary]) -> Array[Array]:
	var path: Array[Array] = []
	var at: Vector3 = shoot["at"]
	var heading: Vector3 = shoot["heading"]
	var aim: Vector3 = shoot["aim"]
	var normal: Vector3 = shoot["normal"]
	var left: float = shoot["length"]
	var loose: bool = shoot["loose"]
	var sway := _ball(rng)
	if normal == Vector3.ZERO and not loose:
		var face := _nearest(at, 0.35)
		if not face.is_empty():
			normal = face["normal"]
			at = face["position"] + normal * stand_off
	path.append([at, normal, heading])
	while left > 0.0:
		left -= STEP
		sway = (sway * 0.82 + _ball(rng) * 0.5).limit_length(1.0)
		if normal != Vector3.ZERO:
			var along := heading + sway * wander + aim * 0.12
			along -= normal * along.dot(normal)
			if along.length() < 0.05:
				along = normal.cross(Vector3.RIGHT if absf(normal.x) < 0.8 else Vector3.UP)
			heading = along.normalized()
			var next := at + heading * STEP
			var ahead := _probe.hit(at, next + heading * stand_off)
			if not ahead.is_empty():
				# An inner corner: turn up the new face.
				var face: Vector3 = ahead["normal"]
				at = ahead["position"] + face * stand_off
				heading = (normal * 0.8 + heading * 0.2 + aim * 0.5).slide(face).normalized()
				normal = face
			else:
				var under := _probe.hit(next, next - normal * (stand_off + 0.05))
				if not under.is_empty():
					normal = under["normal"]
					at = under["position"] + normal * stand_off
				else:
					# The face ended: feel round the edge, or let go.
					var below := next - normal * (stand_off + 0.03)
					var round_edge := _probe.hit(below, below - heading * (STEP * 2.5))
					if not round_edge.is_empty() and rng.randf() < 0.75:
						var old := normal
						normal = round_edge["normal"]
						at = round_edge["position"] + normal * stand_off
						heading = (-old * 0.8 + aim * 0.3 + sway * 0.2).slide(normal).normalized()
					else:
						at = next
						normal = Vector3.ZERO
						left = minf(left, rng.randf_range(0.3, 1.8))
			if rng.randf() < branching * STEP and shoot["order"] < 3 and left > 0.25:
				var side := heading.cross(normal if normal != Vector3.ZERO else Vector3.UP) * (1.0 if rng.randf() < 0.5 else -1.0)
				pending.append({"at": at, "heading": (heading * 0.5 + side).normalized(), "aim": aim,
						"length": left * rng.randf_range(0.3, 0.75), "loose": false,
						"health": clampf(shoot["health"] + rng.randf_range(-0.25, 0.1), 0.0, 1.0), "normal": normal,
						"order": shoot["order"] + 1})
		else:
			# Hanging: the free end falls, sways a little and curls up at the tip.
			var pull := Vector3.DOWN * weight if left > 0.15 else Vector3.UP * 0.12
			heading = (heading + pull + sway * 0.07).normalized()
			var next := at + heading * STEP
			var touch := _probe.hit(at, next + heading * stand_off)
			if touch.is_empty():
				at = next
			else:
				normal = touch["normal"]
				at = touch["position"] + normal * stand_off
				heading = (heading + sway * 0.4).slide(normal)
				heading = heading.normalized() if heading.length() > 0.05 else normal.cross(Vector3.RIGHT).normalized()
		path.append([at, normal, heading])
	return path


## The nearest face within reach ({position, normal}), or empty.
func _nearest(at: Vector3, reach: float) -> Dictionary:
	var best := INF
	var out := {}
	for i in 26:
		var k := i if i < 13 else i + 1
		var ray := Vector3(k % 3 - 1, (k / 3) % 3 - 1, k / 9 - 1).normalized()
		var found := _probe.hit(at, at + ray * reach)
		if not found.is_empty() and at.distance_to(found["position"]) < best:
			best = at.distance_to(found["position"])
			out = found
	return out


static func _ball(rng: RandomNumberGenerator) -> Vector3:
	return Vector3(rng.randf_range(-1.0, 1.0), rng.randf_range(-1.0, 1.0), rng.randf_range(-1.0, 1.0)).limit_length(1.0)


# --- leaves and stems -----------------------------------------------------------------------------------------------


func _dress(rng: RandomNumberGenerator, path: Array[Array], shoot: Dictionary) -> void:
	var length := path.size() * STEP
	var light := (_to_world.basis * to_light).normalized()
	var health: float = shoot["health"]
	_tube(path, length)
	# Vigour falls toward the base, where old stems go bare, and dead strands have lost most of their leaves.
	var due := rng.randf()
	var side := 1.0
	for i in range(1, path.size()):
		var at: Vector3 = path[i][0]
		var normal: Vector3 = path[i][1]
		var heading: Vector3 = path[i][2]
		var to_tip := (path.size() - i) * STEP
		var bare := smoothstep(4.5, 1.5, to_tip) * 0.6 + 0.4
		due += leaves_per_metre * STEP * bare * (0.35 + 0.65 * smoothstep(0.1, 0.5, health))
		while due > 1.0:
			due -= 1.0
			side = -side
			_leaf(rng, at, normal, heading, side, to_tip, health, light)
		if normal != Vector3.ZERO and i % 3 == 0:
			_contact(rng, at - normal * (stand_off - 0.004), normal, smoothstep(0.0, 0.5, to_tip) * health)


func _leaf(rng: RandomNumberGenerator, at: Vector3, normal: Vector3, heading: Vector3, side: float, to_tip: float,
		health: float, light: Vector3) -> void:
	var held := normal != Vector3.ZERO
	var across := heading.cross(normal if held else light)
	across = across.normalized() if across.length() > 0.05 else heading.cross(Vector3.RIGHT + Vector3.UP * 0.3).normalized()
	var stalk := (across * side + _ball(rng) * 0.6 + heading * 0.3).normalized()
	# How far the blade stands out: the outer ones shade the inner ones.
	var out := pow(rng.randf(), 0.7)
	var lift := (normal * lerpf(0.012, 0.085, out)) if held else _ball(rng) * 0.03
	var young := 1.0 - smoothstep(0.05, 0.7, to_tip)
	var size := lerpf(leaf_length.x, leaf_length.y, rng.randf()) * lerpf(1.0, 0.45, young)
	var root := at + stalk * rng.randf_range(0.02, 0.05) + lift
	# The face of the blade: off the wall and to the light. The tip: down, along its stalk a little.
	var face := (normal * 0.75 if held else across * side * 0.25) + light * 0.45 + Vector3.UP * 0.2 + _ball(rng) * 0.5
	var tip := Vector3.DOWN * 0.9 + stalk * 0.75 + _ball(rng) * 0.35
	if held and normal.y > 0.7:
		tip = stalk + heading * 0.3 + _ball(rng) * 0.3
	face = face.normalized()
	tip = tip.slide(face)
	if tip.length() < 0.05:
		return
	tip = tip.normalized()
	# Nothing may cut into the wall: lift the tip out by what it would sink.
	if held:
		var sink := (root + tip * size - at).dot(normal) + stand_off
		if sink < 0.006:
			tip = (tip + normal * (0.006 - sink) / size).normalized()
			face = face.slide(tip).normalized()
	var well := clampf(health + rng.randf_range(-0.3, 0.12) - (0.12 if to_tip > 2.5 else 0.0), 0.0, 1.0)
	var rows := leaf_grid.y
	var row := clampi(floori((1.0 - well) * rows * 0.98), 0, rows - 1)
	if well > 0.5:
		row = mini(0 if rng.randf() < 0.75 else 1, rows - 1)
	var cell := row * leaf_grid.x + rng.randi_range(0, leaf_grid.x - 1)
	var dry := smoothstep(0.3, 0.05, well) * rng.randf_range(0.5, 1.0)
	var shade := rng.randf_range(0.72, 1.12) * lerpf(1.0, 1.25, young)
	var tint := Color(shade * rng.randf_range(0.9, 1.1), shade, shade * rng.randf_range(0.8, 1.05), out if held else 1.0)
	var basis := Basis(tip.cross(face), tip, face).scaled_local(Vector3.ONE * size)
	var variant := 3 if well < 0.25 else rng.randi_range(0, LEAF_VARIANTS - 2)
	_place("leaf|%d" % variant, Transform3D(basis, root), tint, Color(cell, rng.randf(), dry, 1.0 if not held else 0.35))


func _contact(rng: RandomNumberGenerator, at: Vector3, normal: Vector3, strength: float) -> void:
	if strength < 0.1:
		return
	var side := normal.cross(Vector3.UP if absf(normal.y) < 0.8 else Vector3.RIGHT).normalized()
	var size := rng.randf_range(0.22, 0.42)
	var basis := Basis(normal, rng.randf() * TAU) * Basis(side, normal.cross(side), normal)
	_place("contact", Transform3D(basis.scaled_local(Vector3(size, size, 1.0)), at), Color(1, 1, 1, strength), Color())


## The stem as a tube that thickens toward its base, into the chunk of each segment.
func _tube(path: Array[Array], length: float) -> void:
	var back := _to_world.affine_inverse()
	var previous: Array[Vector3] = []
	var previous_normals: Array[Vector3] = []
	var frame := Vector3.ZERO
	var last := 0
	for i in path.size():
		if i % RING != 0 and i != path.size() - 1:
			continue
		var at: Vector3 = back * (path[i][0] as Vector3)
		var ahead: Vector3 = back * (path[mini(i + 1, path.size() - 1)][0] as Vector3)
		var behind: Vector3 = back * (path[maxi(i - 1, 0)][0] as Vector3)
		var along := (ahead - behind).normalized()
		if along == Vector3.ZERO:
			along = Vector3.UP
		if frame == Vector3.ZERO:
			frame = along.cross(Vector3.RIGHT if absf(along.x) < 0.8 else Vector3.UP).normalized()
		frame = (frame - along * frame.dot(along)).normalized()
		var other := along.cross(frame)
		var to_tip := length - i * STEP
		var radius := 0.0012 + 0.0022 * sqrt(maxf(to_tip, 0.0))
		var ring: Array[Vector3] = []
		var normals: Array[Vector3] = []
		for k in SIDES:
			var angle := TAU * k / SIDES
			var out := frame * cos(angle) + other * sin(angle)
			ring.append(at + out * radius)
			normals.append(out)
		if i > 0:
			var tool := _tool(at)
			for k in SIDES:
				var n := (k + 1) % SIDES
				var u0 := float(k) / SIDES
				var u1 := float(k + 1) / SIDES
				var v0 := last * STEP * 6.0
				var v1 := i * STEP * 6.0
				# Young ends are green, old wood shows its bark.
				var wood := Color(1, 1, 1, 1).lerp(Color(0.9, 1.25, 0.5), 1.0 - smoothstep(0.1, 0.9, to_tip))
				for corner: Array in [[previous[k], previous_normals[k], u0, v0], [previous[n], previous_normals[n], u1, v0],
						[ring[n], normals[n], u1, v1], [previous[k], previous_normals[k], u0, v0], [ring[n], normals[n], u1, v1],
						[ring[k], normals[k], u0, v1]]:
					tool.set_color(wood)
					tool.set_normal(corner[1])
					tool.set_uv(Vector2(corner[2], corner[3]))
					tool.add_vertex(corner[0])
		last = i
		previous = ring
		previous_normals = normals


func _chunk(at: Vector3) -> String:
	return "%d,%d,%d" % [floori(at.x / CHUNK), floori(at.y / CHUNK), floori(at.z / CHUNK)]


func _tool(at: Vector3) -> SurfaceTool:
	var key := _chunk(at)
	if not _tubes.has(key):
		var tool := SurfaceTool.new()
		tool.begin(Mesh.PRIMITIVE_TRIANGLES)
		_tubes[key] = tool
	return _tubes[key]


func _place(part: String, world: Transform3D, tint: Color, custom: Color) -> void:
	var t := _to_world.affine_inverse() * world
	var key := "%s@%s" % [part, _chunk(t.origin)]
	if not _batches.has(key):
		_batches[key] = PackedFloat32Array()
	_batches[key].append_array(PackedFloat32Array([
		t.basis.x.x, t.basis.y.x, t.basis.z.x, t.origin.x,
		t.basis.x.y, t.basis.y.y, t.basis.z.y, t.origin.y,
		t.basis.x.z, t.basis.y.z, t.basis.z.z, t.origin.z,
		tint.r, tint.g, tint.b, tint.a, custom.r, custom.g, custom.b, custom.a,
	]))


# --- drawing ----------------------------------------------------------------------------------------------------


func _show() -> void:
	if not is_inside_tree():
		return
	for child in get_children(true):
		if child.has_meta(&"aaa_vine"):
			remove_child(child)
			child.free()
	if growth == null:
		return
	_shown_density = AaaQuality.value("foliage_density")
	# Fewer leaves, each larger: the plant keeps most of its cover, though not all (a leaf twice the size shows).
	var grow := pow(_shown_density, -THINNED_GROWTH)
	var leaves := _leaf_material()
	var contact := ShaderMaterial.new()
	contact.shader = load(CONTACT_SHADER)
	var quad := QuadMesh.new()
	var blades := {}
	for i in growth.keys.size():
		var buffer := growth.thinned(i, _shown_density, grow)
		if buffer.is_empty():
			continue
		var part := growth.keys[i].get_slice("@", 0)
		var multi := MultiMesh.new()
		multi.transform_format = MultiMesh.TRANSFORM_3D
		multi.use_colors = true
		multi.use_custom_data = true
		if part == "contact":
			multi.mesh = quad
		else:
			if not blades.has(part):
				blades[part] = leaf_mesh(int(part.get_slice("|", 1)))
			multi.mesh = blades[part]
		multi.instance_count = buffer.size() / STRIDE
		multi.buffer = buffer
		var node := MultiMeshInstance3D.new()
		node.multimesh = multi
		node.material_override = contact if part == "contact" else leaves
		if part == "contact":
			node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_add(node, growth.keys[i])
	var bark := StandardMaterial3D.new()
	bark.albedo_texture = bark_albedo
	bark.albedo_color = Color(0.62, 0.52, 0.42) if bark_albedo != null else Color(0.16, 0.11, 0.07)
	bark.vertex_color_use_as_albedo = true
	bark.roughness = 0.9
	for stems in growth.film:
		var node := MeshInstance3D.new()
		node.mesh = stems
		node.material_override = bark
		_add(node, "stems")


func _add(node: GeometryInstance3D, label: String) -> void:
	node.name = label.validate_node_name()
	node.set_meta(&"aaa_vine", true)
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	node.visibility_range_end = visible_to
	node.layers = render_layers
	node.add_to_group(AaaSurfaceProbe.IGNORE_GROUP)
	add_child(node, false, Node.INTERNAL_MODE_FRONT)


func _leaf_material() -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = load(LEAF_SHADER)
	for entry: Array in [[&"albedo_texture", leaf_albedo], [&"normal_texture", leaf_normal], [&"atlas_grid", leaf_grid],
			[&"instanced", true], [&"tint", leaf_tint], [&"transmission", transmission], [&"wind_amplitude", wind_amplitude]]:
		material.set_shader_parameter(entry[0], entry[1])
	return material


## A living leaf 1 m long: its stalk at the origin, tip toward +Y, upper face toward +Z, folded along the midrib and
## drooping at the tip. 0 to 2 are shapes of a healthy blade, 3 a withered one. UV fills one atlas cell, its Y
## from tip to stalk (what the wind bends).
static func leaf_mesh(variant: int) -> ArrayMesh:
	const ACROSS := 4
	const ALONG := 4
	var shape: Array = [[0.25, 0.18, 0.02], [0.4, 0.32, 0.04], [0.15, 0.05, 0.05], [1.3, 0.7, 0.08]][variant]
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	tool.set_smooth_group(0)
	for j in ALONG + 1:
		var t := float(j) / ALONG
		# The midrib bends back by `droop` radians over the blade's length.
		var bend: float = shape[1] * 2.0 * t
		var middle := Vector3(0.0, sin(bend) / maxf(shape[1] * 2.0, 1e-3), -(1.0 - cos(bend)) / maxf(shape[1] * 2.0, 1e-3))
		var up := Vector3(0.0, sin(bend), cos(bend))
		for i in ACROSS + 1:
			var s := float(i) / ACROSS - 0.5
			var angle: float = shape[0] * (0.5 + t * 0.7)
			var wave: float = shape[2] * sin(t * 9.0 + signf(s) * 1.3) * absf(s) * 2.0
			var at := middle + Vector3(s * cos(angle), 0.0, 0.0) + up * (absf(s) * sin(angle) + wave)
			tool.set_uv(Vector2(float(i) / ACROSS, 1.0 - t))
			tool.add_vertex(at)
	for j in ALONG:
		for i in ACROSS:
			var a := j * (ACROSS + 1) + i
			for k: int in [0, ACROSS + 1, 1, 1, ACROSS + 1, ACROSS + 2]:
				tool.add_index(a + k)
	tool.generate_normals()
	tool.generate_tangents()
	# The vertex format of an imported plant, so all leaves share their compiled pipelines.
	return tool.commit(null, Mesh.ARRAY_FLAG_COMPRESS_ATTRIBUTES)
