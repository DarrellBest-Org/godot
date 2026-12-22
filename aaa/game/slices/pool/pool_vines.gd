extends RefCounted
## The climbers that got into the hall (addons/aaa_foliage/vine.gd): in at the heads of the broken sun-side windows, over
## the wall tops, up from the deck's cracked wall foot and down over the basin's coping. The builder calls `build(root)` once the
## walls and basin stand; the growth is saved in pool_vines.res.

const OUT := "res://slices/pool/pool_vines.res"
## The vines' own visual layer: graffiti and posters are on the wall, not on the leaves in front of it.
const LAYER := 18


static func build(root: Node3D) -> void:
	var vine := AaaVine.new()
	vine.name = "Vines"
	vine.vine_seed = 5
	vine.render_layers = 1 << (LAYER - 1)
	for group: String in ["Graffiti", "Posters", "Decals"]:
		for decal: Decal in root.get_node(group).find_children("*", "Decal", true, false):
			decal.cull_mask &= ~vine.render_layers
	vine.to_light = Vector3(0.25, 0.45, 0.85)
	vine.leaf_albedo = load("res://foliage/vine_leaves_albedo.png")
	vine.leaf_normal = load("res://foliage/vine_leaves_normal.png")
	vine.bark_albedo = load("res://assets/polyhaven/jacaranda_tree/textures/jacaranda_tree_branches_diff_1k.jpg")
	var down := Vector3.DOWN
	var up := Vector3.UP
	vine.sources = [
		# Over the wall's top at the piers: a heavy curtain down one, lighter on others. Columns stand at x = -8, -4, 0, 4, 8.
		AaaVine.source(Vector3(-8.0, 6.6, 5.45), down, 80, Vector2(0.6, 6.0), 0.3, 0.05),
		AaaVine.source(Vector3(-7.3, 6.75, 5.8), Vector3(0.6, -0.5, -0.2), 34, Vector2(0.4, 2.6), 0.35, 0.15),
		AaaVine.source(Vector3(0.0, 6.7, 5.45), down, 26, Vector2(0.4, 2.8), 0.3, 0.2),
		AaaVine.source(Vector3(4.0, 6.6, 5.45), down, 60, Vector2(0.5, 4.6), 0.3, 0.06),
		AaaVine.source(Vector3(4.8, 6.8, 5.8), Vector3(0.7, -0.4, -0.2), 26, Vector2(0.4, 2.2), 0.4, 0.3),
		AaaVine.source(Vector3(-4.0, 6.8, 5.45), down, 16, Vector2(0.3, 1.6), 0.25, 0.3),
		# From the cracked foot of the wall, up the piers to meet them, and along the sills.
		AaaVine.source(Vector3(-8.0, 0.05, 5.5), up, 26, Vector2(0.6, 3.4), 0.3),
		AaaVine.source(Vector3(4.0, 0.05, 5.5), up, 18, Vector2(0.5, 2.6), 0.3),
		AaaVine.source(Vector3(8.0, 0.05, 5.5), up, 16, Vector2(0.4, 2.2), 0.3),
		# Out of the deck's edge and over the coping into the basin.
		AaaVine.source(Vector3(-1.2, 0.08, 3.35), Vector3(0.1, 0.0, -1.0), 34, Vector2(0.6, 2.6), 0.6, 0.0),
		AaaVine.source(Vector3(-2.4, 0.08, 3.4), Vector3(-0.2, 0.0, -1.0), 20, Vector2(0.6, 2.2), 0.5, 0.0),
		# The end walls: from the corner by the breaker and by the far bench.
		AaaVine.source(Vector3(-11.8, 0.05, -5.6), Vector3(0.0, 1.0, 0.25), 30, Vector2(0.6, 4.6), 0.4),
		AaaVine.source(Vector3(11.8, 0.05, 4.6), Vector3(0.0, 1.0, -0.2), 36, Vector2(0.6, 4.8), 0.5),
	]
	root.add_child(vine)
	vine.owner = root
	vine.grow(root)
	var error := ResourceSaver.save(vine.growth, OUT, ResourceSaver.FLAG_COMPRESS)
	if error != OK:
		push_error("Could not save %s (%d)" % [OUT, error])
	vine.growth = ResourceLoader.load(OUT, "", ResourceLoader.CACHE_MODE_REPLACE)
	print("BUILD VINES %s" % vine.counts())
