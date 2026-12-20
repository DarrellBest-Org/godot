@tool
class_name AaaIvy
extends Node3D
## Ivy on a flat wall: stems that climb from the foot of the wall (or trail down from its top) with a
## seeded random walk, fork now and then, and carry leaves that stand off the wall at a tilt. The wall is
## this node's XY plane, its face toward +Z, the area `wall_size` wide (X, centred) and high (Y, from 0).
## Leaves are alpha-cut cards with the leaf texture (`aaa leaf`), tinted per leaf, lit through from behind.
## Built at _ready and when a property changes; the mesh is not saved with the scene.

@export var wall_size := Vector2(3.0, 4.0):
	set(value):
		wall_size = value
		_rebuild()
## Stems that start along the base (or the top, when trailing).
@export_range(1, 64) var stems := 6:
	set(value):
		stems = value
		_rebuild()
## Share of the wall's height the longest stem reaches.
@export_range(0.05, 1.0, 0.01) var reach := 0.8:
	set(value):
		reach = value
		_rebuild()
## Hang down from the top edge instead of climbing from the base.
@export var trailing := false:
	set(value):
		trailing = value
		_rebuild()
## Leaves per metre of stem.
@export_range(1.0, 120.0, 0.5) var leaf_density := 40.0:
	set(value):
		leaf_density = value
		_rebuild()
@export_range(0.02, 0.4, 0.005) var leaf_size := 0.11:
	set(value):
		leaf_size = value
		_rebuild()
@export var leaf_texture: Texture2D:
	set(value):
		leaf_texture = value
		_rebuild()
@export var ivy_seed := 1:
	set(value):
		ivy_seed = value
		_rebuild()

const STEP := 0.06
const STEM_WIDTH := 0.012
const BRANCH_CHANCE := 0.035
const MAX_SEGMENTS := 20000

var _mesh: MeshInstance3D
## Leaves placed by the last build (for tests and reports).
var leaf_count := 0


func _ready() -> void:
	_rebuild()


func _rebuild() -> void:
	if not is_inside_tree():
		return
	if _mesh == null:
		_mesh = MeshInstance3D.new()
		_mesh.name = "Mesh"
		_mesh.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		add_child(_mesh, false, Node.INTERNAL_MODE_FRONT)
	var rng := RandomNumberGenerator.new()
	rng.seed = ivy_seed
	var stem_tool := SurfaceTool.new()
	stem_tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	var leaf_tool := SurfaceTool.new()
	leaf_tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	leaf_count = 0

	var climb := -1.0 if trailing else 1.0
	var start_y := wall_size.y if trailing else 0.0
	# Each pending stem: [position, heading (radians from straight along the climb), length left].
	var pending: Array[Array] = []
	for i in stems:
		var x := (float(i) + rng.randf()) / float(stems) * wall_size.x - wall_size.x * 0.5
		var length := wall_size.y * reach * rng.randf_range(0.45, 1.0)
		pending.append([Vector2(x, start_y), rng.randf_range(-0.3, 0.3), length])
	var segments := 0
	while not pending.is_empty() and segments < MAX_SEGMENTS:
		var stem: Array = pending.pop_back()
		var at: Vector2 = stem[0]
		var heading: float = stem[1]
		var left: float = stem[2]
		while left > 0.0 and segments < MAX_SEGMENTS:
			heading = clampf(heading + rng.randf_range(-0.35, 0.35), -1.1, 1.1)
			var next := at + Vector2(sin(heading), cos(heading) * climb) * STEP
			if absf(next.x) > wall_size.x * 0.5 or next.y < 0.0 or next.y > wall_size.y:
				break
			_stem_segment(stem_tool, at, next)
			_leaves_along(leaf_tool, rng, at, next)
			if rng.randf() < BRANCH_CHANCE:
				pending.append([next, heading + rng.randf_range(0.5, 1.0) * (1.0 if rng.randf() < 0.5 else -1.0),
					left * rng.randf_range(0.3, 0.7)])
			at = next
			left -= STEP
			segments += 1

	var mesh := ArrayMesh.new()
	var stem_material := StandardMaterial3D.new()
	stem_material.albedo_color = Color(0.22, 0.17, 0.11)
	stem_material.roughness = 0.9
	stem_tool.generate_normals()
	stem_tool.set_material(stem_material)
	stem_tool.commit(mesh)
	if leaf_count > 0:
		var leaf_material := StandardMaterial3D.new()
		leaf_material.albedo_texture = leaf_texture
		leaf_material.vertex_color_use_as_albedo = true
		leaf_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
		leaf_material.alpha_scissor_threshold = 0.5
		leaf_material.cull_mode = BaseMaterial3D.CULL_DISABLED
		leaf_material.roughness = 0.55
		leaf_material.backlight_enabled = true
		leaf_material.backlight = Color(0.35, 0.45, 0.15)
		leaf_tool.generate_normals()
		leaf_tool.set_material(leaf_material)
		leaf_tool.commit(mesh)
	_mesh.mesh = mesh


func _stem_segment(tool: SurfaceTool, a: Vector2, b: Vector2) -> void:
	var across := Vector3(b.y - a.y, -(b.x - a.x), 0.0).normalized() * STEM_WIDTH * 0.5
	var lift := Vector3(0.0, 0.0, 0.01)
	var pa := Vector3(a.x, a.y, 0.0) + lift
	var pb := Vector3(b.x, b.y, 0.0) + lift
	for v: Vector3 in [pa - across, pb - across, pb + across, pa - across, pb + across, pa + across]:
		tool.add_vertex(v)


func _leaves_along(tool: SurfaceTool, rng: RandomNumberGenerator, a: Vector2, b: Vector2) -> void:
	var expected := leaf_density * a.distance_to(b)
	var count := int(expected) + (1 if rng.randf() < expected - floorf(expected) else 0)
	for i in count:
		var base := a.lerp(b, rng.randf())
		var size := leaf_size * rng.randf_range(0.6, 1.3)
		var spin := rng.randf_range(-PI, PI)
		var tilt := rng.randf_range(0.35, 1.0)  # radians off the wall
		# The card: stalk at the stem, the blade standing off the wall, turned about the wall's normal.
		var up := Vector3(sin(spin), cos(spin), 0.0)
		var side := Vector3(cos(spin), -sin(spin), 0.0)
		var out_dir := (up * cos(tilt) + Vector3(0.0, 0.0, sin(tilt))).normalized()
		var root := Vector3(base.x, base.y, 0.015)
		var half := side * size * 0.5
		var top := root + out_dir * size
		var green := rng.randf_range(0.75, 1.15)
		var colour := Color(green * rng.randf_range(0.85, 1.1), green, green * rng.randf_range(0.7, 1.0))
		if rng.randf() < 0.08:
			colour = Color(1.25, 1.0, 0.55)  # an autumn leaf
		tool.set_color(colour)
		var corners := [root - half, root + half, top + half, top - half]
		var uvs := [Vector2(0, 1), Vector2(1, 1), Vector2(1, 0), Vector2(0, 0)]
		for k: int in [0, 1, 2, 0, 2, 3]:
			tool.set_uv(uvs[k])
			tool.add_vertex(corners[k])
		leaf_count += 1
