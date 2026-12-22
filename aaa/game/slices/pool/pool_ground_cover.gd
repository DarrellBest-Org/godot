extends RefCounted
## What has settled and grown on the pool's floors (addons/aaa_foliage): one cover for the deck, one for the
## drained basin. The builder calls `build(root)` last, when every wall and prop is in place; the placement is saved
## in pool_ground_<name>.res, so the scene holds two nodes and no instances.

const OUT := "res://slices/pool/pool_ground_%s.res"
## Written out in full so the validator and the export see that they are used: [scene, albedo, alpha, normal].
const PLANTS := {
	"grass_bermuda_01": [
		"res://assets/polyhaven/grass_bermuda_01/grass_bermuda_01_1k.gltf",
		"res://assets/polyhaven/grass_bermuda_01/textures/grass_bermuda_01_diff_1k.jpg",
		"res://assets/polyhaven/grass_bermuda_01/grass_bermuda_01_alpha_1k.jpg",
		"res://assets/polyhaven/grass_bermuda_01/textures/grass_bermuda_01_nor_gl_1k.jpg",
	],
	"weed_plant_02": [
		"res://assets/polyhaven/weed_plant_02/weed_plant_02_1k.gltf",
		"res://assets/polyhaven/weed_plant_02/textures/weed_plant_02_diff_1k.jpg",
		"res://assets/polyhaven/weed_plant_02/weed_plant_02_alpha_1k.jpg",
		"res://assets/polyhaven/weed_plant_02/textures/weed_plant_02_nor_gl_1k.jpg",
	],
	"dandelion_01": [
		"res://assets/polyhaven/dandelion_01/dandelion_01_1k.gltf",
		"res://assets/polyhaven/dandelion_01/textures/dandelion_01_diff_1k.jpg",
		"res://assets/polyhaven/dandelion_01/dandelion_01_alpha_1k.jpg",
		"res://assets/polyhaven/dandelion_01/textures/dandelion_01_nor_gl_1k.jpg",
	],
	"nettle_plant": [
		"res://assets/polyhaven/nettle_plant/nettle_plant_1k.gltf",
		"res://assets/polyhaven/nettle_plant/textures/nettle_plant_diff_1k.jpg",
		"res://assets/polyhaven/nettle_plant/nettle_plant_alpha_1k.jpg",
		"res://assets/polyhaven/nettle_plant/textures/nettle_plant_nor_gl_1k.jpg",
	],
	"moss_01": [
		"res://assets/polyhaven/moss_01/moss_01_1k.gltf",
		"res://assets/polyhaven/moss_01/textures/moss_01_diff_1k.jpg",
		"res://assets/polyhaven/moss_01/moss_01_alpha_1k.jpg",
		"res://assets/polyhaven/moss_01/textures/moss_01_nor_gl_1k.jpg",
	],
}
const DEPTH := 1.8
## Where vines hang and panes are out: leaves come down here (world xyz, reach).
const LEAF_FALL: Array[Vector4] = [
	Vector4(-7.0, 0.0, 5.2, 2.4), Vector4(5.0, 0.0, 5.2, 2.2), Vector4(-11.4, 0.0, -3.6, 1.8), Vector4(11.4, 0.0, 3.0, 2.0),
	Vector4(-1.5, 0.0, 2.6, 2.6), Vector4(0.0, 0.0, 0.0, 2.4), Vector4(6.5, 0.0, 2.4, 1.8), Vector4(-6.8, 0.0, -2.4, 1.6),
	Vector4(-1.0, 0.0, -5.6, 1.6), Vector4(10.8, 0.0, -5.2, 1.6),
]
## Leaks: under the roof's holes and the broken gutters over the sun-side windows.
const LEAKS: Array[Vector4] = [
	Vector4(-7.0, 0.0, 5.6, 1.6), Vector4(1.0, 0.0, 5.7, 1.2), Vector4(5.4, 0.0, 5.7, 1.3), Vector4(-11.2, 0.0, -4.6, 1.2),
	Vector4(-7.4, 0.0, 2.6, 1.5), Vector4(2.0, 0.0, -2.7, 1.3), Vector4(7.4, 0.0, 2.4, 1.4), Vector4(10.9, 0.0, 5.2, 1.1),
]
## The walkthrough's straight legs on the deck and through the basin (world x0, z0, x1, z1).
const ROUTE := [[-13.2, -1.0, -11.0, -1.0], [-11.2, -4.4, -11.0, -1.0], [-11.0, -4.4, 10.2, -4.4], [10.2, -4.4, 10.2, 4.4],
		[-9.8, 4.4, 10.2, 4.4], [-9.8, -2.0, -9.2, 4.4], [-9.2, -2.0, -4.6, -2.0], [-4.6, -2.0, 1.5, 0.6]]
const CLEARANCE := 0.35


static func build(root: Node3D) -> void:
	var group := Node3D.new()
	group.name = "GroundCover"
	root.add_child(group)
	group.owner = root
	var probe := AaaSurfaceProbe.from_scene(root)

	var deck := _cover("deck", Vector3(0.0, 0.42, 0.0), Vector3(23.9, 1.1, 11.9), 41)
	deck.joint_spacing = 0.2
	deck.leaves = 16000
	deck.weed_clumps = 110
	deck.moss = 1.05
	deck.sprigs = 6000
	# Heaps and banks of debris: the boxes stop short of their thin rims, where leaves and weeds do lie.
	deck.exclude = [_box(deck, Vector3(7.0, 0.0, -4.7), Vector3(3.3, 3.0, 2.3)),
			_box(deck, Vector3(2.0, 0.0, 5.5), Vector3(2.8, 3.0, 0.9))]

	var basin := _cover("basin", Vector3(0.0, -1.25, 0.0), Vector3(15.95, 1.2, 5.95), 42)
	basin.joint_spacing = 0.25
	basin.leaves = 10000
	basin.weed_clumps = 44
	basin.moss = 1.15
	basin.sprigs = 6000
	basin.exclude = [_box(basin, Vector3(-3.0, -DEPTH, -1.0), Vector3(2.9, 3.0, 2.5)),
			_box(basin, Vector3(-1.7, -DEPTH, 2.2), Vector3(5.6, 3.0, 1.6)),
			_box(basin, Vector3(3.2, -DEPTH, -2.35), Vector3(4.6, 3.0, 1.3))]

	for cover: AaaGroundCover in [deck, basin]:
		group.add_child(cover)
		cover.owner = root
		cover.bake(root, probe)
		var path := OUT % cover.name.to_lower()
		var error := ResourceSaver.save(cover.cover, path, ResourceSaver.FLAG_COMPRESS)
		if error != OK:
			push_error("Could not save %s (%d)" % [path, error])
		cover.cover = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
		print("BUILD COVER %s %s" % [cover.name, cover.counts()])


static func _cover(label: String, centre: Vector3, size: Vector3, cover_seed: int) -> AaaGroundCover:
	var cover := AaaGroundCover.new()
	cover.name = label.capitalize()
	cover.position = centre
	cover.region = size
	cover.cover_seed = cover_seed
	# The sun as build_pool.gd sets it: 21.4 degrees up, 28 degrees round from the windows' axis.
	var up := deg_to_rad(21.4)
	var round_by := deg_to_rad(28.0)
	cover.to_sun = Vector3(sin(round_by) * cos(up), sin(up), cos(round_by) * cos(up))
	cover.leaf_albedo = load("res://foliage/litter_leaves_albedo.png")
	cover.leaf_normal = load("res://foliage/litter_leaves_normal.png")
	cover.leaf_sources = _local(LEAF_FALL, centre)
	cover.wet_points = _local(LEAKS, centre)
	cover.weed_sets = [
		_plants("grass_bermuda_01", "*_medium_*,*_small_*,*_seedling_*", Vector2i(30, 90), 0.2, Vector2(1.3, 2.8), 0.5),
		_plants("grass_bermuda_01", "*_medium_*,*_small_*", Vector2i(20, 60), 0.14, Vector2(1.6, 3.2), 0.5),
		_plants("grass_bermuda_01", "*_small_*,*_dead_*,*_flattened_*", Vector2i(30, 70), 0.32, Vector2(1.2, 2.2), 0.6),
		_plants("weed_plant_02", "*", Vector2i(1, 4), 0.26, Vector2(0.6, 1.15), 0.35),
		_plants("dandelion_01", "*_c_*,*_d_*,*_e_*", Vector2i(1, 5), 0.24, Vector2(0.8, 1.4), 0.2),
		_plants("nettle_plant", "*", Vector2i(4, 12), 0.22, Vector2(1.3, 3.0), 0.3),
	]
	cover.sprig_set = _plants("moss_01", "*", Vector2i.ONE, 0.0, Vector2(0.5, 1.1), 0.0)
	cover.moss_albedo = load("res://assets/polyhaven/concrete_moss/concrete_moss_diff_2k.jpg")
	cover.moss_height = load("res://assets/polyhaven/concrete_moss/concrete_moss_disp_2k.jpg")
	for leg: Array in ROUTE:
		var low := Vector3(minf(leg[0], leg[2]) - CLEARANCE, -3.0, minf(leg[1], leg[3]) - CLEARANCE) - centre
		var high := Vector3(maxf(leg[0], leg[2]) + CLEARANCE, 3.0, maxf(leg[1], leg[3]) + CLEARANCE) - centre
		cover.weed_exclude.append(AABB(low, high - low))
	return cover


static func _plants(id: String, pattern: String, count: Vector2i, radius: float, size: Vector2, lean: float) -> Dictionary:
	var files: Array = PLANTS[id]
	return AaaGroundCover.weed_set(files[0], pattern, count, radius, size, files[1], files[2], files[3], lean)


static func _local(points: Array[Vector4], centre: Vector3) -> Array[Vector4]:
	var out: Array[Vector4] = []
	for point in points:
		out.append(point - Vector4(centre.x, 0.0, centre.z, 0.0))
	return out


static func _box(cover: AaaGroundCover, at: Vector3, size: Vector3) -> AABB:
	return AABB(at - cover.position - size * 0.5, size)
