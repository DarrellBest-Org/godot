extends RefCounted
## What stands outside the pool hall's windows: scanned broadleaf trees and bushes on leafy ground, on the sun side
## (+Z, seen against the light) and the north side. Data for `build_pool.gd`; call `build(root)` once, before saving.
## Nothing here is baked, and nothing casts a shadow: the hall's sun patches and its lightmap stay as they are.

const MODELS := "res://foliage/trees/%s.glb"
const FAR_MODELS := "res://foliage/trees/%s_far.tscn"
const GROUND := "res://assets/polyhaven/forest_leaves_02/"
## Below the deck, so the drained basin (which ends inside the walls) never meets it.
const GROUND_Y := -0.25
const WALL_Z := 6.4
## Where cameras can be: the hall, its basin and the entrance corridor, inside the walls.
const VIEWERS := AABB(Vector3(-17.0, -2.0, -WALL_Z), Vector3(30.0, 9.5, 2.0 * WALL_Z))
## [name, models, centre (x, z), region, count, spacing, scale range, seed, far_radii]. The last keeps every plant a mesh
## on HIGH from anywhere in the hall; bushes are small, so theirs is more of their own sizes.
const STANDS := [
	["SouthNear", ["tree_small_02", "island_tree_01"], Vector2(0.0, 14.0), Vector2(34.0, 9.0), 6, 4.5, Vector2(1.5, 2.1), 4, 12.0],
	["SouthFar", ["tree_small_02", "island_tree_01"], Vector2(2.0, 29.0), Vector2(60.0, 16.0), 7, 5.0, Vector2(2.0, 2.9), 9, 12.0],
	["SouthBrush", ["searsia_lucida_a"], Vector2(0.0, 16.0), Vector2(44.0, 16.0), 26, 1.7, Vector2(0.7, 1.5), 13, 50.0],
	["NorthNear", ["tree_small_02", "island_tree_01"], Vector2(0.0, -14.0), Vector2(30.0, 9.0), 4, 4.2, Vector2(1.5, 2.1), 21, 12.0],
	["NorthFar", ["tree_small_02", "island_tree_01"], Vector2(0.0, -28.0), Vector2(56.0, 14.0), 4, 5.0, Vector2(2.0, 2.8), 22, 12.0],
	["NorthBrush", ["searsia_lucida_a"], Vector2(0.0, -15.0), Vector2(36.0, 14.0), 10, 1.8, Vector2(0.7, 1.5), 23, 50.0],
]


static func build(root: Node3D) -> Node3D:
	var group := Node3D.new()
	group.name = "Trees"
	_add(root, root, group)
	for entry: Array in STANDS:
		var stand := AaaTreeStand.new()
		stand.name = entry[0]
		var models: Array[PackedScene] = []
		var far_models: Array[PackedScene] = []
		for model: String in entry[1]:
			models.append(load(MODELS % model))
			far_models.append(load(FAR_MODELS % model))
		stand.models = models
		stand.far_models = far_models
		stand.viewers = VIEWERS
		stand.position = Vector3(entry[2].x, GROUND_Y, entry[2].y)
		stand.region = entry[3]
		stand.count = entry[4]
		stand.spacing = entry[5]
		stand.scale_range = entry[6]
		stand.stand_seed = entry[7]
		stand.far_radii = entry[8]
		stand.cast_shadows = false
		# Seen from a room exposed for its shade: crowns must stay darker than the sky between them.
		stand.transmission = 0.95
		stand.tint_a = Color(0.58, 0.74, 0.50)
		stand.tint_b = Color(0.76, 0.70, 0.42)
		_add(root, group, stand)
	var material := StandardMaterial3D.new()
	material.albedo_texture = load(GROUND + "forest_leaves_02_diffuse_1k.jpg")
	material.normal_enabled = true
	material.normal_texture = load(GROUND + "forest_leaves_02_nor_gl_1k.jpg")
	material.albedo_color = Color(0.55, 0.52, 0.45)
	material.roughness = 0.95
	material.uv1_triplanar = true
	material.uv1_world_triplanar = true
	material.uv1_scale = Vector3.ONE * 0.4
	for side: float in [1.0, -1.0]:
		var ground := MeshInstance3D.new()
		ground.name = "Ground" + ("South" if side > 0.0 else "North")
		var plane := PlaneMesh.new()
		plane.size = Vector2(90.0, 45.0)
		plane.material = material
		ground.mesh = plane
		ground.position = Vector3(0.0, GROUND_Y, side * (WALL_Z + 22.5))
		ground.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		ground.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_add(root, group, ground)
	return group


static func _add(root: Node3D, parent: Node, node: Node) -> void:
	parent.add_child(node)
	node.owner = root
