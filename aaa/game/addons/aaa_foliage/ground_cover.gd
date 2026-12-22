@tool
class_name AaaGroundCover
extends Node3D
## What a floor left to itself collects, placed where it would really be. Fallen leaves drift against walls and
## into corners and pile up there; weeds and grass root in wall feet and tile joints where light reaches; moss
## closes over damp, shaded joints and climbs wall feet. Each spot is judged with rays against the scene's own faces
## (AaaSurfaceProbe): light from the sun and the sky, water from crevices, rain through open roofs and `wet_points`.
##
## The box `region` (centred on this node) says which floors: rays fall from its top, so set the top under tables or
## ceilings that should not catch leaves. A builder calls `bake(scene_root)` once and saves `cover`; at load the
## node only fills MultiMeshes. Same seed and scene, same cover. The sheets of moss and the leaves cast and receive
## the scene's own shadows and light probes; nothing here enters a lightmap.

const LEAF_SHADER := "res://addons/aaa_foliage/shaders/leaf.gdshader"
const PLANT_SHADER := "res://addons/aaa_foliage/shaders/plant.gdshader"
const FILM_SHADER := "res://addons/aaa_foliage/shaders/moss_film.gdshader"
const STRIDE := AaaCoverData.STRIDE
const LEAF_VARIANTS := 4
const FILM_LIFT := 0.0025
const CHUNK := 3.0

@export var region := Vector3(10.0, 2.0, 10.0)
@export var cover_seed := 1
## Direction toward the sun.
@export var to_sun := Vector3(0.3, 0.4, 0.87)
## Boxes to keep clear in this node's space: walk routes, piles that have their own surface.
@export var exclude: Array[AABB] = []
## Boxes that keep only weeds out: floors people walk, where leaves still blow about.
@export var weed_exclude: Array[AABB] = []
## Tile size on the world grid (0: no joints). Weeds root in joints, moss starts there.
@export var joint_spacing := 0.0
## Drips and leaks in this node's space: xyz the spot, w its reach in metres.
@export var wet_points: Array[Vector4] = []

@export_group("Leaves")
@export_range(0, 40000) var leaves := 0
@export var leaf_albedo: Texture2D
@export var leaf_normal: Texture2D
@export var leaf_grid := Vector2i(4, 4)
@export var leaf_length := Vector2(0.045, 0.1)
## How much more likely a leaf rests at a wall's foot than in the open.
@export_range(0.0, 60.0) var drift := 14.0
## Where leaves come in (openings, plants overhead), in this node's space: xyz the spot, w its reach in metres.
@export var leaf_sources: Array[Vector4] = []

@export_group("Weeds")
## Clumps of weeds and grass; each takes one entry of `weed_scenes`.
@export_range(0, 400) var weed_clumps := 0
## Scanned plant sets (scenes holding one mesh per plant) and for each the mesh names to use, as a pattern list
## ("*_small_*,*_medium_*"), plants per clump, clump radius (m) and scale range: see `weed_set`.
@export var weed_sets: Array[Dictionary] = []

@export_group("Moss")
## Highest density of the film (0: no moss); above 1 it closes over whole tiles in the dampest corners.
@export_range(0.0, 2.0) var moss := 0.0
@export var moss_albedo: Texture2D
@export var moss_height: Texture2D
@export var moss_tint := Color(0.8, 0.95, 0.7)
@export var moss_cell := 0.06
## Real moss sprigs standing out of the film where it is thickest.
@export_range(0, 40000) var sprigs := 0
@export var sprig_set: Dictionary = {}

@export_group("")
@export var cover: AaaCoverData:
	set(value):
		cover = value
		_show()
@export_range(5.0, 200.0) var visible_to := 45.0

var _probe: AaaSurfaceProbe
var _noise := FastNoiseLite.new()
var _batches: Dictionary[String, PackedFloat32Array] = {}
var _to_world := Transform3D.IDENTITY


## One plant set for `weed_sets` and `sprig_set`.
static func weed_set(scene: String, pattern: String, plants: Vector2i, radius: float, size: Vector2, albedo: String,
		alpha: String, normal: String, lean: float = 0.15) -> Dictionary:
	return {"scene": scene, "pattern": pattern, "plants": plants, "radius": radius, "size": size, "albedo": albedo,
			"alpha": alpha, "normal": normal, "lean": lean}

var _shown_density := -1.0
var _shown_shadows := 2


func _ready() -> void:
	add_to_group(AaaQuality.QUALITY_GROUP)
	_show()


## AaaQuality calls this when a preset is applied.
func quality_changed() -> void:
	if _shown_density != AaaQuality.value("foliage_density") or _shown_shadows != AaaQuality.value("ground_cover_shadows"):
		_show()


## Instances drawn per kind ("leaves", "plants", "moss"), for tests and reports.
func counts() -> Dictionary:
	var out := {"leaves": 0, "plants": 0, "moss": 0, "film_triangles": 0}
	if cover == null:
		return out
	for i in cover.keys.size():
		var kind: String = {"leaf": "leaves", "weed": "plants", "sprig": "moss"}[cover.keys[i].get_slice("|", 0)]
		out[kind] += cover.buffers[i].size() / STRIDE
	for film in cover.film:
		out["film_triangles"] += film.surface_get_array_index_len(0) / 3
	return out


# --- placing ----------------------------------------------------------------------------------------------------


## Places everything on the faces under `root` (this node may be in it) and stores the result in `cover`.
func bake(root: Node, probe: AaaSurfaceProbe = null) -> void:
	_probe = probe if probe != null else AaaSurfaceProbe.from_scene(root)
	_to_world = _world_transform(root)
	_noise.seed = cover_seed
	_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_noise.fractal_octaves = 3
	_noise.frequency = 0.9
	_batches = {}
	var data := AaaCoverData.new()
	if moss > 0.0:
		data.film = _grow_moss()
	if weed_clumps > 0 and not weed_sets.is_empty():
		_root_weeds()
	if leaves > 0:
		_drop_leaves()
	for key: String in _batches:
		data.keys.append(key)
		data.buffers.append(_batches[key])
	_batches = {}
	_probe = null
	cover = data


func _world_transform(root: Node) -> Transform3D:
	var out := transform
	var at := get_parent()
	while at != null and at != root.get_parent():
		if at is Node3D:
			out = (at as Node3D).transform * out
		at = at.get_parent()
	return out


func _rng(stream: int) -> RandomNumberGenerator:
	var rng := RandomNumberGenerator.new()
	rng.seed = hash([cover_seed, stream])
	return rng


## The floor under a point of the region (x, z in this node's space): {position, normal} in world space, or empty.
func _floor(x: float, z: float) -> Dictionary:
	var top := _to_world * Vector3(x, region.y * 0.5, z)
	var found := _probe.hit(top, _to_world * Vector3(x, -region.y * 0.5, z))
	if found.is_empty() or (found["normal"] as Vector3).y < AaaSurfaceProbe.FLOOR_NORMAL:
		return {}
	return found


func _excluded(world: Vector3, weeds: bool = false) -> bool:
	var at := _to_world.affine_inverse() * world
	for box in exclude + weed_exclude if weeds else exclude:
		if box.has_point(at):
			return true
	return false


func _pull(points: Array[Vector4], world: Vector3) -> float:
	var at := _to_world.affine_inverse() * world
	var out := 0.0
	for point in points:
		var away := Vector2(at.x - point.x, at.z - point.z).length() / maxf(point.w, 0.01)
		out = maxf(out, exp(-away * away))
	return out


## Water at a floor spot, 0..1: crevices hold it, rain and leaks bring it.
func _water(at: Vector3, wall_distance: float) -> float:
	var out := 0.55 * exp(-wall_distance / 0.14) + 0.75 * _pull(wet_points, at)
	if _probe.rain(at):
		out += 0.35
	return clampf(out, 0.0, 1.0)


func _drop_leaves() -> void:
	var rng := _rng(1)
	var piled := {}
	var placed := 0
	var tries := 0
	var heaviest := 1.0 + drift
	while placed < leaves and tries < leaves * 60:
		tries += 1
		var x := (rng.randf() - 0.5) * region.x
		var z := (rng.randf() - 0.5) * region.z
		var ground := _floor(x, z)
		if ground.is_empty():
			continue
		var at: Vector3 = ground["position"]
		if _excluded(at):
			continue
		var wall := _probe.wall(at, 0.7)
		var near: float = exp(-pow(wall["distance"] / 0.16, 1.4)) if wall["distance"] < INF else 0.0
		# Wind leaves drifts of its own, long and patchy, and bare floor between them.
		var patch := smoothstep(0.0, 0.5, _noise.get_noise_2d(at.x, at.z * 1.6))
		var weight := (0.05 + 1.5 * patch * patch + drift * near * (0.15 + 0.85 * smoothstep(-0.35, 0.35, _noise.get_noise_2d(at.x * 0.8 + 31.0, at.z * 0.8))))
		if not leaf_sources.is_empty():
			weight *= 0.18 + 1.3 * _pull(leaf_sources, at)
		if rng.randf() * heaviest > weight:
			continue
		var cell := Vector3i((at / 0.06).round())
		var under: int = piled.get(cell, 0)
		piled[cell] = under + 1
		placed += 1
		_leaf(rng, at, ground["normal"], under, near)


func _leaf(rng: RandomNumberGenerator, at: Vector3, normal: Vector3, under: int, near: float) -> void:
	var length := lerpf(leaf_length.x, leaf_length.y, pow(rng.randf(), 1.4))
	# On bare floor a leaf lies nearly flat; on others and against a wall it props up.
	var loose := minf(under, 5) / 5.0
	var tilt := rng.randfn(0.0, 0.05 + 0.3 * loose + 0.12 * near)
	var roll := rng.randfn(0.0, 0.05 + 0.25 * loose)
	var basis := _upright(normal, rng.randf() * TAU) * Basis(Vector3.RIGHT, tilt) * Basis(Vector3.BACK, roll)
	if rng.randf() < 0.45:
		basis = basis * Basis(Vector3.BACK, PI)  # face down
	var lift := 0.002 + under * 0.0045 + absf(sin(tilt)) * length * 0.35 + absf(sin(roll)) * length * 0.2
	var variant := rng.randi_range(0, LEAF_VARIANTS - 1)
	if loose < 0.3 and rng.randf() < 0.4:
		variant = 0
	var shade := rng.randf_range(0.55, 1.1)
	# Old litter goes grey-brown; this year's keeps its colour.
	var age := rng.randf()
	var tint := Color(shade, shade * lerpf(1.0, 0.92, age), shade * lerpf(1.0, 0.9, age), clampf(1.0 - loose * 0.4, 0.3, 1.0))
	_place("leaf|%d" % variant, Transform3D(basis.scaled_local(Vector3.ONE * length), at + normal * lift), tint,
			Color(rng.randi_range(0, leaf_grid.x * leaf_grid.y - 1), rng.randf(), age * 0.35, 0.0))


func _root_weeds() -> void:
	var rng := _rng(2)
	var spots: Array[Dictionary] = []
	# Judge many spots, keep the best few apart: a real floor's few weeds are where they can live.
	var tries := weed_clumps * 40
	for i in tries:
		var x := (rng.randf() - 0.5) * region.x
		var z := (rng.randf() - 0.5) * region.z
		var ground := _floor(x, z)
		if ground.is_empty() or _excluded(ground["position"]):
			continue
		var at: Vector3 = ground["position"]
		var wall := _probe.wall(at, 0.35)
		var along := Vector3.ZERO
		if wall["distance"] < 0.3:
			var out: Vector3 = wall["normal"]
			at += out * (0.012 - (wall["distance"] as float))
			along = out.cross(Vector3.UP).normalized()
		elif joint_spacing > 0.0:
			if rng.randf() < 0.5:
				at.x = roundf(at.x / joint_spacing) * joint_spacing
				along = Vector3.BACK
			else:
				at.z = roundf(at.z / joint_spacing) * joint_spacing
				along = Vector3.RIGHT
		else:
			continue
		if _excluded(at, true):
			continue
		var light := 0.65 * _probe.sun(at, to_sun) + 0.9 * _probe.sky(at)
		var water := _water(at, 0.0 if wall["distance"] < 0.3 else 0.5)
		var score := sqrt(clampf(light, 0.0, 1.0) * (0.15 + water)) * rng.randf_range(0.5, 1.0)
		spots.append({"at": at, "along": along, "score": score, "wall": wall.get("normal", Vector3.ZERO) if wall["distance"] < 0.3 else Vector3.ZERO})
	spots.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a["score"] > b["score"])
	var taken: Array[Vector3] = []
	for spot in spots:
		if taken.size() >= weed_clumps or spot["score"] < 0.12:
			break
		var at: Vector3 = spot["at"]
		if taken.any(func(other: Vector3) -> bool: return other.distance_to(at) < 0.35):
			continue
		taken.append(at)
		_clump(rng, weed_sets[rng.randi_range(0, weed_sets.size() - 1)], spot, "weed")


func _clump(rng: RandomNumberGenerator, plants: Dictionary, spot: Dictionary, kind: String) -> void:
	var names := _mesh_names(plants)
	if names.is_empty():
		return
	var centre: Vector3 = spot["at"]
	var along: Vector3 = spot["along"]
	var away: Vector3 = spot["wall"]
	var count := rng.randi_range((plants["plants"] as Vector2i).x, (plants["plants"] as Vector2i).y)
	var radius: float = plants["radius"]
	var vigour := lerpf(0.75, 1.1, spot["score"])
	var dry := rng.randf_range(0.0, 0.3)
	for i in count:
		# Along the crack mostly, a little out of it; the middle of a clump is its oldest, tallest part.
		var t := rng.randfn(0.0, 0.5)
		var at := centre + along * t * radius + along.cross(Vector3.UP) * rng.randfn(0.0, 0.1) * radius
		if away != Vector3.ZERO:
			at += away * maxf(0.0, 0.004 - (at - centre).dot(away))
		var down := _probe.hit(at + Vector3(0.0, 0.1, 0.0), at - Vector3(0.0, 0.1, 0.0))
		if down.is_empty() or _excluded(at, true):
			continue
		at = down["position"]
		var size := lerpf((plants["size"] as Vector2).x, (plants["size"] as Vector2).y, rng.randf()) * vigour * clampf(1.15 - absf(t) * 0.6, 0.45, 1.15)
		var lean: float = plants["lean"]
		var up := (Vector3.UP + away * rng.randf_range(0.2, 1.6) * lean + along * clampf(t, -1.5, 1.5) * lean \
				+ Vector3(rng.randfn(0, 0.5), 0.0, rng.randfn(0, 0.5)) * lean).normalized()
		var green := rng.randf_range(0.6, 0.95)
		_place("%s|%s|%s" % [kind, plants["scene"], names[rng.randi_range(0, names.size() - 1)]],
				Transform3D(_upright(up, rng.randf() * TAU).scaled_local(Vector3.ONE * size), at - Vector3(0.0, 0.002, 0.0)),
				Color(green * rng.randf_range(0.95, 1.12), green, green * rng.randf_range(0.8, 1.0), 1.0),
				Color(0.0, rng.randf(), clampf(dry + rng.randfn(0.0, 0.15), 0.0, 0.9), 1.0))


## Growth of moss at a floor spot, 0..moss: damp, out of the sun, patchy.
func _moss_at(at: Vector3, wall_distance: float) -> float:
	var water := _water(at, wall_distance)
	if water < 0.08:
		return 0.0  # most of a floor: skip the light rays
	var shade := 1.0 - 0.75 * _probe.sun(at, to_sun)
	var light := smoothstep(0.0, 0.12, _probe.sky(at)) * 0.6 + 0.4
	var patch := smoothstep(-0.35, 0.4, _noise.get_noise_2d(at.x * 1.5 - 17.0, at.z * 1.5 + 5.0))
	return moss * water * shade * light * patch


func _grow_moss() -> Array[ArrayMesh]:
	var columns := int(region.x / moss_cell)
	var rows := int(region.z / moss_cell)
	var inverse := _to_world.affine_inverse()
	var spots := {}  # grid cell to {position, normal, density, wall}
	for iz in rows + 1:
		for ix in columns + 1:
			var ground := _floor(ix * moss_cell - region.x * 0.5, iz * moss_cell - region.z * 0.5)
			if ground.is_empty() or _excluded(ground["position"]):
				continue
			var at: Vector3 = ground["position"]
			var wall := _probe.wall(at, 0.6)
			ground["density"] = _moss_at(at, wall["distance"])
			ground["wall"] = wall
			spots[Vector2i(ix, iz)] = ground
	if sprigs > 0 and not sprig_set.is_empty():
		_moss_sprigs(spots)
	var chunks := {}  # chunk to its grid cells
	for cell: Vector2i in spots:
		var chunk := Vector2i((Vector2(cell) * moss_cell / CHUNK).floor())
		if not chunks.has(chunk):
			chunks[chunk] = [] as Array[Vector2i]
		chunks[chunk].append(cell)
	var out: Array[ArrayMesh] = []
	for chunk: Vector2i in chunks:
		var tool := SurfaceTool.new()
		tool.begin(Mesh.PRIMITIVE_TRIANGLES)
		var vertices := _moss_on_floor(tool, spots, chunks[chunk], inverse)
		vertices = _moss_on_walls(tool, spots, chunks[chunk], inverse, vertices)
		if vertices > 0:
			tool.generate_tangents()
			out.append(tool.commit())
	return out


func _moss_on_floor(tool: SurfaceTool, spots: Dictionary, cells: Array[Vector2i], inverse: Transform3D) -> int:
	var index := {}
	for cell in cells:
		var corners: Array[Vector2i] = [cell, cell + Vector2i(1, 0), cell + Vector2i(1, 1), cell + Vector2i(0, 1)]
		if not corners.all(func(c: Vector2i) -> bool: return spots.has(c)):
			continue
		var heights := corners.map(func(c: Vector2i) -> float: return (spots[c]["position"] as Vector3).y)
		var densities := corners.map(func(c: Vector2i) -> float: return spots[c]["density"])
		if heights.max() - heights.min() > moss_cell * 0.35 or densities.max() < 0.1:
			continue
		for corner in corners:
			if index.has(corner):
				continue
			index[corner] = index.size()
			var normal: Vector3 = spots[corner]["normal"]
			tool.set_normal(inverse.basis * normal)
			tool.set_uv(Vector2(corner))
			tool.set_color(Color(1, 1, 1, clampf(spots[corner]["density"], 0.0, 1.0)))
			tool.add_vertex(inverse * ((spots[corner]["position"] as Vector3) + normal * _mound(spots[corner])))
		for k: int in [0, 1, 2, 0, 2, 3]:
			tool.add_index(index[corners[k]])
	return index.size()


## The film turns the corner: strips up the wall's foot, thinning out with height.
func _moss_on_walls(tool: SurfaceTool, spots: Dictionary, cells: Array[Vector2i], inverse: Transform3D, vertex: int) -> int:
	const LEVELS: Array[float] = [0.0, 0.05, 0.11, 0.19, 0.3]
	for cell in cells:
		var wall: Dictionary = spots[cell]["wall"]
		var density: float = spots[cell]["density"]
		if wall["distance"] > moss_cell * 0.75 or density < 0.12:
			continue
		var out: Vector3 = wall["normal"]
		var side := Vector3.UP.cross(out).normalized()
		var foot: Vector3 = spots[cell]["position"]
		foot -= out * (wall["distance"] as float)
		# Only where the wall is really there, over the strip's whole face.
		var solid := true
		for corner: Vector2 in [Vector2(-0.5, 0.02), Vector2(0.5, 0.02), Vector2(-0.5, 0.3), Vector2(0.5, 0.3)]:
			var on := foot + side * corner.x * moss_cell + Vector3.UP * corner.y
			var found := _probe.hit(on + out * 0.05, on - out * 0.02)
			solid = solid and not found.is_empty() and absf((found["position"] as Vector3 - foot).dot(out)) < 0.008
		if not solid:
			continue
		for level in LEVELS.size():
			for s: float in [-0.5, 0.5]:
				var at := foot + side * s * moss_cell + Vector3.UP * LEVELS[level]
				var climb := 0.5 + 0.9 * smoothstep(-0.3, 0.5, _noise.get_noise_3d(at.x * 3.0, 0.0, at.z * 3.0))
				var here := density * 1.15 * clampf(1.0 - LEVELS[level] / (0.3 * climb), 0.0, 1.0)
				tool.set_normal(inverse.basis * out)
				tool.set_uv(Vector2(s, -LEVELS[level]))
				# Red: how far joints lead the growth. Green: a wall's foot sees less than the probes in mid-air do.
				tool.set_color(Color(0.35, 0.3, 1.0, clampf(here, 0.0, 1.0)))
				tool.add_vertex(inverse * (at + out * FILM_LIFT))
		for level in LEVELS.size() - 1:
			var a := vertex + level * 2
			for k: int in [0, 2, 1, 1, 2, 3]:
				tool.add_index(a + k)
		vertex += LEVELS.size() * 2
	return vertex


func _moss_sprigs(spots: Dictionary) -> void:
	var rng := _rng(3)
	var damp: Array = spots.values().filter(func(s: Dictionary) -> bool: return s["density"] > 0.62)
	var names := _mesh_names(sprig_set)
	if damp.is_empty() or names.is_empty():
		return
	# Never denser than a real mat (a sprig a square centimetre), however few spots are damp.
	for i in mini(sprigs, int(damp.size() * moss_cell * moss_cell * 10000.0)):
		var spot: Dictionary = damp[rng.randi_range(0, damp.size() - 1)]
		var at: Vector3 = spot["position"] + Vector3(rng.randf() - 0.5, 0.0, rng.randf() - 0.5) * moss_cell
		var up := (Vector3.UP + Vector3(rng.randfn(0, 0.45), 0, rng.randfn(0, 0.45))).normalized()
		var size := lerpf((sprig_set["size"] as Vector2).x, (sprig_set["size"] as Vector2).y, rng.randf())
		var tone := rng.randf_range(0.9, 1.6)
		_place("sprig|%s|%s" % [sprig_set["scene"], names[rng.randi_range(0, names.size() - 1)]],
				Transform3D(_upright(up, rng.randf() * TAU).scaled_local(Vector3.ONE * size), at + Vector3(0, _mound(spot) - 0.007 * size, 0)),
				Color(tone * rng.randf_range(0.85, 1.05), tone, tone * 0.8, 1.0), Color(0, rng.randf(), rng.randf_range(0.0, 0.2), 0.0))


## How far the mat stands off the floor at a grid spot: nothing at its rim, a cushion where it is thick.
func _mound(spot: Dictionary) -> float:
	var at: Vector3 = spot["position"]
	var lumps := 0.55 + 0.45 * _noise.get_noise_2d(at.x * 9.0, at.z * 9.0)
	return FILM_LIFT + 0.028 * smoothstep(0.62, 1.05, spot["density"]) * lumps


func _place(part: String, world: Transform3D, tint: Color, custom: Color) -> void:
	var t := _to_world.affine_inverse() * world
	var key := "%s@%d,%d" % [part, floori(t.origin.x / CHUNK), floori(t.origin.z / CHUNK)]
	if not _batches.has(key):
		_batches[key] = PackedFloat32Array()
	_batches[key].append_array(PackedFloat32Array([
		t.basis.x.x, t.basis.y.x, t.basis.z.x, t.origin.x,
		t.basis.x.y, t.basis.y.y, t.basis.z.y, t.origin.y,
		t.basis.x.z, t.basis.y.z, t.basis.z.z, t.origin.z,
		tint.r, tint.g, tint.b, tint.a, custom.r, custom.g, custom.b, custom.a,
	]))


## A basis whose Y is `up`, turned by `yaw` about it.
static func _upright(up: Vector3, yaw: float) -> Basis:
	var side := up.cross(Vector3.FORWARD if absf(up.z) < 0.9 else Vector3.RIGHT).normalized()
	return Basis(up, yaw) * Basis(side, up, side.cross(up))


# --- drawing ----------------------------------------------------------------------------------------------------


func _show() -> void:
	if not is_inside_tree():
		return
	for child in get_children(true):
		if child.has_meta(&"aaa_cover"):
			remove_child(child)
			child.free()
	if cover == null:
		return
	_shown_density = AaaQuality.value("foliage_density")
	_shown_shadows = AaaQuality.value("ground_cover_shadows")
	var materials := {}
	var meshes := {}
	for i in cover.keys.size():
		var buffer := cover.thinned(i, _shown_density)
		if buffer.is_empty():
			continue
		var parts := cover.keys[i].get_slice("@", 0).split("|")
		var multi := MultiMesh.new()
		multi.transform_format = MultiMesh.TRANSFORM_3D
		multi.use_colors = true
		multi.use_custom_data = true
		match parts[0]:
			"leaf":
				if not meshes.has(parts[1]):
					meshes[parts[1]] = leaf_mesh(int(parts[1]))
				multi.mesh = meshes[parts[1]]
				if not materials.has("leaf"):
					materials["leaf"] = _leaf_material()
			_:
				if not meshes.has(parts[1]):
					meshes[parts[1]] = _plant_meshes(parts[1])
				multi.mesh = meshes[parts[1]].get(parts[2])
				if not materials.has(parts[1]):
					materials[parts[1]] = _plant_material(parts[1])
		if multi.mesh == null:
			push_warning("%s: %s has no mesh %s any more; bake the cover again" % [get_path(), parts[1], parts[2]])
			continue
		multi.instance_count = buffer.size() / STRIDE
		multi.buffer = buffer
		var node := MultiMeshInstance3D.new()
		node.multimesh = multi
		node.material_override = materials["leaf" if parts[0] == "leaf" else parts[1]]
		if _shown_shadows < (2 if parts[0] == "leaf" else 1):
			node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_add(node, cover.keys[i].get_file())
	for film in cover.film:
		var node := MeshInstance3D.new()
		node.mesh = film
		if not materials.has("film"):
			materials["film"] = _film_material()
		node.material_override = materials["film"]
		node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_add(node, "film")


func _add(node: GeometryInstance3D, label: String) -> void:
	node.name = label.validate_node_name()
	node.set_meta(&"aaa_cover", true)
	node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	node.visibility_range_end = visible_to
	node.add_to_group(AaaSurfaceProbe.IGNORE_GROUP)
	add_child(node, false, Node.INTERNAL_MODE_FRONT)


func _leaf_material() -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = load(LEAF_SHADER)
	material.set_shader_parameter(&"albedo_texture", leaf_albedo)
	material.set_shader_parameter(&"normal_texture", leaf_normal)
	material.set_shader_parameter(&"atlas_grid", leaf_grid)
	material.set_shader_parameter(&"instanced", true)
	material.set_shader_parameter(&"transmission", 0.35)
	material.set_shader_parameter(&"transmission_tint", Color(0.95, 0.6, 0.25))
	material.set_shader_parameter(&"roughness", 0.75)
	material.set_shader_parameter(&"saturation", 0.8)
	material.set_shader_parameter(&"wind_amplitude", 0.0)
	return material


func _plant_material(scene: String) -> ShaderMaterial:
	var plants := sprig_set
	for entry in weed_sets:
		if entry["scene"] == scene:
			plants = entry
	var material := ShaderMaterial.new()
	material.shader = load(PLANT_SHADER)
	for entry: Array in [[&"albedo_texture", "albedo"], [&"alpha_texture", "alpha"], [&"normal_texture", "normal"]]:
		if String(plants.get(entry[1], "")) != "":
			material.set_shader_parameter(entry[0], load(plants[entry[1]]))
	if plants == sprig_set:
		material.set_shader_parameter(&"shade_height", 0.02)
		material.set_shader_parameter(&"roughness", 0.85)
	return material


func _film_material() -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = load(FILM_SHADER)
	material.set_shader_parameter(&"albedo_texture", moss_albedo)
	material.set_shader_parameter(&"height_texture", moss_height)
	material.set_shader_parameter(&"joint_spacing", joint_spacing)
	material.set_shader_parameter(&"tint", moss_tint)
	return material


static func _mesh_names(plants: Dictionary) -> PackedStringArray:
	var out := PackedStringArray()
	var scene: Node = (load(plants["scene"]) as PackedScene).instantiate()
	for node in scene.find_children("*", "MeshInstance3D", true, false):
		for pattern in String(plants["pattern"]).split(","):
			if String(node.name).match(pattern.strip_edges()):
				out.append(node.name)
				break
	scene.free()
	return out


static func _plant_meshes(scene_path: String) -> Dictionary:
	var out := {}
	var scene: Node = (load(scene_path) as PackedScene).instantiate()
	for node: MeshInstance3D in scene.find_children("*", "MeshInstance3D", true, false):
		out[String(node.name)] = _without_white(node.mesh)
	scene.free()
	return out


## The mesh without vertex colours when they are all white, which is what a shader reads when there are none: one plant
## exported with them would have every pipeline of the plant shader compiled again for its vertex format.
static func _without_white(source: Mesh) -> Mesh:
	var mesh := source as ArrayMesh
	if mesh == null:  # a primitive: no vertex colours
		return source
	var out := ArrayMesh.new()
	var found := false
	for i in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(i)
		var colours: Variant = arrays[Mesh.ARRAY_COLOR]
		if colours != null and (colours as PackedColorArray).count(Color.WHITE) == (colours as PackedColorArray).size():
			arrays[Mesh.ARRAY_COLOR] = null
			found = true
		var lods := {}
		var data := RenderingServer.mesh_get_surface(mesh.get_rid(), i)
		var wide := mesh.surface_get_array_len(i) > 65536
		for lod: Dictionary in data.get("lods", []):
			var bytes: PackedByteArray = lod["index_data"]
			var index := bytes.to_int32_array() if wide else PackedInt32Array()
			for k in 0 if wide else bytes.size() / 2:
				index.append(bytes.decode_u16(k * 2))
			lods[lod["edge_length"]] = index
		out.add_surface_from_arrays(mesh.surface_get_primitive_type(i), arrays, [], lods,
				mesh.surface_get_format(i) & Mesh.ARRAY_FLAG_COMPRESS_ATTRIBUTES)
		out.surface_set_material(i, mesh.surface_get_material(i))
	return out if found else mesh


## A fallen leaf 1 m long, lying on y = 0 about its middle, tip toward -Z: 0 flat, 1 cupped, 2 rolled in from the
## sides, 3 twisted with its tip up. UV fills one atlas cell (stalk at the bottom), UV2.x runs from stalk to tip.
static func leaf_mesh(variant: int) -> ArrayMesh:
	const ACROSS := 6
	const ALONG := 8
	var shape: Array = [[0.03, 0.04, 0.0], [0.22, 0.3, 0.15], [0.12, 1.1, -0.2], [0.35, 0.35, 0.9]][variant]
	var points := PackedVector3Array()
	for j in ALONG + 1:
		var t := float(j) / ALONG
		for i in ACROSS + 1:
			var s := float(i) / ACROSS - 0.5
			# Bend the width about the midrib onto an arc, then raise the ends, then twist along the length.
			var fold: float = shape[1] * (0.6 + 0.8 * t)
			var angle := s * 2.0 * fold
			var x := sin(angle) / maxf(2.0 * fold, 1e-3) if fold > 0.02 else s
			var y := (1.0 - cos(angle)) / maxf(2.0 * fold, 1e-3) if fold > 0.02 else 0.0
			y += shape[0] * pow(absf(t - 0.45) * 1.8, 2.0) + 0.012 * sin(t * 17.0 + s * 9.0)
			var turn: float = shape[2] * (t - 0.4)
			points.append(Vector3(x * cos(turn) - y * sin(turn), y * cos(turn) + x * sin(turn), 0.5 - t))
	var lowest := INF
	for point in points:
		lowest = minf(lowest, point.y)
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	tool.set_smooth_group(0)
	for j in ALONG + 1:
		for i in ACROSS + 1:
			tool.set_uv(Vector2(float(i) / ACROSS, 1.0 - float(j) / ALONG))
			tool.set_uv2(Vector2(float(j) / ALONG, 0.0))
			tool.add_vertex(points[j * (ACROSS + 1) + i] - Vector3(0.0, lowest, 0.0))
	for j in ALONG:
		for i in ACROSS:
			var a := j * (ACROSS + 1) + i
			for k: int in [0, ACROSS + 1, 1, 1, ACROSS + 1, ACROSS + 2]:
				tool.add_index(a + k)
	tool.generate_normals()
	tool.generate_tangents()
	return tool.commit()
