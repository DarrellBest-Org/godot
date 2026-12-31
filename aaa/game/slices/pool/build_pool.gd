extends SceneTree
## Assembles the pool slice from the kit and saves it as `pool.tscn`:
##
##     godot --headless --path game --script res://slices/pool/build_pool.gd
##
## The room is data here, not hand-placed nodes, so a layout change is a reviewable diff and the scene can
## always be rebuilt from the kit. The script keeps the scene's baked lightmap reference if one exists;
## rebake after any change that moves geometry or light (tools: `aaa bake`).
##
## Space: X is the hall's length (24 m), Z its width (12 m, windows on +Z, the sun side), Y up. The deck is
## Y = 0, the walls 7 m to a barrel vault rising 3 m more, the basin 16 x 6 m and 1.8 m deep in the middle of the hall.

const KIT := "res://kit/pool/pool_%s.glb"
const OUT := "res://slices/pool/pool.tscn"
const SEED := 7
const HALF_X := 12.0
const HALF_Z := 6.0
const WALL_OFFSET := 0.15
const BASIN_X := 8.0
const BASIN_Z := 3.0
const DEPTH := 1.8
## Visual layer of the drained basin's floor, which the puddle mirror leaves out.
const MIRROR_LAYER := 20
## What the mirrors draw: everything but the debris's crumbs (rubble_field.gd CRUMB_LAYER), too small to miss there.
const MIRRORED_LAYERS := 0xFFFFF & ~(1 << 17)
const SKY_HDRI := "res://assets/polyhaven/je_gray_02/je_gray_02_4k.hdr"
const SKY_ENERGY := 1.0
## Where the photo's sun is: u across the panorama (measured on the 4k file) and degrees above the horizon.
const SKY_SUN_U := 0.5996
const SUN_ELEVATION := 21.4
const SUN_AZIMUTH := 28.0

var _root: Node3D
var _kit: Dictionary[String, PackedScene] = {}


func _initialize() -> void:
	_root = Node3D.new()
	_root.name = "Pool"
	_root.set_script(load("res://slices/pool/pool.gd"))
	_build_shell()
	_build_basin()
	_build_props()
	_build_bunting()
	_build_graffiti()
	_build_posters()
	_build_decals()
	load("res://slices/pool/pool_vines.gd").build(_root)
	_build_lighting()
	_build_wear()
	_build_wetness()
	_build_gameplay()
	load("res://slices/pool/pool_trees.gd").build(_root)
	_build_audio()
	load("res://slices/pool/pool_ground_cover.gd").build(_root)
	var packed := PackedScene.new()
	var error := packed.pack(_root)
	if error == OK:
		error = ResourceSaver.save(packed, OUT)
	print("BUILD %s %s nodes=%d" % ["OK" if error == OK else "FAIL", OUT, _count(_root)])
	_root.free()
	quit(0 if error == OK else 1)


func _to_sun() -> Vector3:
	var elevation := deg_to_rad(SUN_ELEVATION)
	var azimuth := deg_to_rad(SUN_AZIMUTH)
	return Vector3(-sin(azimuth) * cos(elevation), sin(elevation), cos(azimuth) * cos(elevation))


## Godot looks a world direction up at R(sky_rotation)^-1 * direction and reads u = atan2(x, -z) / TAU there
## (engine sky.glsl panorama_coords; sky.cpp inverts the orientation). Turning the sky by yaw about +Y moves the
## photo's sun from azimuth u * TAU to u * TAU - yaw; pick yaw so it lands on the Sun node's direction.
## (It was half a turn and a sign off until 2026-12-21: the photo's sun was behind the player.)
func _sky_yaw() -> float:
	var to_sun := _to_sun()
	var wanted := atan2(to_sun.x, -to_sun.z)
	return fposmod(SKY_SUN_U * TAU - wanted, TAU)  # one turn at most (was 6.42 rad, the same as 0.137)


# --- geometry ------------------------------------------------------------------------------------------

func _build_shell() -> void:
	var floors := _group("Floors")
	for x in range(-11, 12, 2):
		for z in range(-5, 6, 2):
			if absf(x) > BASIN_X or absf(z) > BASIN_Z:
				_place(floors, "floor_2x2", Vector3(x, 0, z))
	# The basin's long edges sit at z = +-3, off the 2 m grid: a 1 m strip of deck closes each side (before, a slit
	# 0.65 m wide ran behind the coping, open to the outside and to a falling player).
	for x in range(-7, 8, 2):
		for z in [-BASIN_Z - 0.5, BASIN_Z + 0.5]:
			_place(floors, "floor_2x1", Vector3(x, 0, z))

	# Walls, roof, gallery and fittings are a scene of their own (build_hall.gd, built before this).
	_add(_root, (load("res://slices/pool/pool_hall.tscn") as PackedScene).instantiate())

	# The entrance corridor: a dark 4 x 2 m stub behind the door, so the hall is first seen from shade.
	var corridor := _group("Corridor")
	for x: float in [-13.3, -15.3]:
		_place(corridor, "floor_2x2", Vector3(x, 0, -1))
		_place(corridor, "ceiling_2x2", Vector3(x, 4, -1))
		_place(corridor, "wall_solid_2x4", Vector3(x, 0, -2 - WALL_OFFSET))
		_place(corridor, "wall_solid_2x4", Vector3(x, 0, WALL_OFFSET))
	_place(corridor, "wall_solid_2x4", Vector3(-16.3 - WALL_OFFSET, 0, -1), 90)
	# The hall's plaster, so the passage and the wall round its door are one job.
	_replace_material(corridor, "plaster", load("res://materials/hall_plaster.tres"))


## Swaps a kit material (by its slot's name) on every piece under `parent`.
func _replace_material(parent: Node3D, slot: String, material: Material) -> void:
	for piece in parent.get_children():
		for mesh: MeshInstance3D in piece.find_children("*", "MeshInstance3D", true, false):
			for surface in mesh.mesh.get_surface_count():
				var own := mesh.mesh.surface_get_material(surface)
				if own != null and own.resource_name == slot:
					_root.set_editable_instance(piece, true)  # so the override is saved
					mesh.set_surface_override_material(surface, material)


func _build_basin() -> void:
	var basin := _group("Basin")
	for x in range(-7, 8, 2):
		for z in range(-2, 3, 2):
			var tile := _place(basin, "basin_floor_2x2", Vector3(x, -DEPTH, z))
			# The puddle mirror below must not see the floor it reflects in (editable, so the layer is saved).
			_root.set_editable_instance(tile, true)
			for mesh in tile.find_children("*", "VisualInstance3D", true, false):
				(mesh as VisualInstance3D).layers = 1 << (MIRROR_LAYER - 1)
		_edge(basin, Vector3(x, 0, -BASIN_Z), 0, x == 3)
		_edge(basin, Vector3(x, 0, BASIN_Z), 180, x == -5)
	for z in range(-2, 3, 2):
		_edge(basin, Vector3(-BASIN_X, 0, z), 90, false, z != -2)
		_edge(basin, Vector3(BASIN_X, 0, z), -90, z == 2)
	_place(basin, "steps_2", Vector3(-BASIN_X, 0, -2), 90)
	_place(basin, "ladder", Vector3(4, 0, -BASIN_Z))
	_place(basin, "ladder", Vector3(-3, 0, BASIN_Z), 180)

	# Drained: the basin floor holds puddles (the wetness map below), not a water sheet. They mirror the hall.
	var mirror := AaaPlanarReflection.new()
	mirror.name = "PuddleMirror"
	mirror.position = Vector3(0.0, -DEPTH, 0.0)
	mirror.materials = [load("res://materials/tile_pool.tres")]
	mirror.receiver_layer = MIRROR_LAYER
	mirror.strength = 1.0
	mirror.mirror_layers = MIRRORED_LAYERS
	_add(basin, mirror)

	# The deck's wet tile mirrors the hall too. This mirror's camera sits below the deck, over the basin, so it
	# needs the engine's oblique near plane to see past the deck's own slabs and the basin walls (on a stock Godot the
	# receiving floor would have to sit on the mirror layer instead).
	var deck_mirror := AaaPlanarReflection.new()
	deck_mirror.name = "DeckMirror"
	deck_mirror.position = Vector3.ZERO
	deck_mirror.materials = [load("res://materials/tile_floor.tres")]
	deck_mirror.extent = Vector2(24.0, 12.0)
	deck_mirror.strength = 1.0
	deck_mirror.mirror_layers = MIRRORED_LAYERS
	deck_mirror.needs_oblique = true
	_add(basin, deck_mirror)


## One 2 m run of the basin's edge: the tiled wall below and the coping stone on the deck.
func _edge(parent: Node3D, at: Vector3, yaw: float, broken: bool, coping: bool = true) -> void:
	_place(parent, "basin_wall_2", at, yaw)
	if coping:
		_place(parent, "coping_2_broken" if broken else "coping_2", at, yaw)


func _build_props() -> void:
	var props := _group("Props")
	_place(props, "bench_2", Vector3(-3, 0, -5.45))
	_place(props, "bench_2", Vector3(9.6, 0, 5.3), 3)
	_place(props, "starting_block", Vector3(8.75, 0, -2))
	for z in range(-5, 6, 2):
		_place(props, "pipe_run_2", Vector3(HALF_X - 0.012, 2.6, z), -90)
	_place(props, "debris_a", Vector3(-3, -DEPTH, -1.75), 20)
	_place(props, "debris_b", Vector3(5, -DEPTH, 1), 140)
	_place(props, "debris_c", Vector3(7, 0, -5.2), 65)
	_place(props, "debris_a", Vector3(-11.2, 0, 5.2), 250)
	_place(props, "debris_b", Vector3(1.5, -DEPTH, -2.4), 300)
	# Fallen plaster, brick and concrete: one heap on the deck against the north wall, one slumped against the basin's
	# north wall. Fragments are generated when the scene loads (addons/aaa_rubble), never stored.
	_rubble(props, "RubbleDeck", Vector3(7, 0, -4.7), Vector2(3.4, 2.4), 0.7, 60000, 11, 0.24)
	_rubble(props, "RubbleBasin", Vector3(-3, -DEPTH, -2.0), Vector2(3.6, 1.8), 0.5, 35000, 12, 0.24)
	_large_debris(props, "WreckDeck", ^"../RubbleDeck", Vector3(7, 0, -4.7), Vector2(3.2, 2.0), Rect2(-4.6, -1.25, 9.2, 2.55), 9, 6, 31)
	_large_debris(props, "WreckBasin", ^"../RubbleBasin", Vector3(-3, -DEPTH, -2.0), Vector2(3.6, 1.8), Rect2(-4.9, -0.95, 9.8, 3.2), 9, 5, 32)
	_metal_debris(props, "SteelDeck", ^"../RubbleDeck", Vector3(7, 0, -4.7), Vector2(3.0, 1.9), Rect2(-4.6, -1.2, 9.2, 2.5), [3, 3, 1], 71)
	_metal_debris(props, "SteelBasin", ^"../RubbleBasin", Vector3(-3, -DEPTH, -2.0), Vector2(3.2, 1.6), Rect2(-4.9, -0.9, 9.8, 3.1), [3, 4, 1], 72)
	# Banks of fallen wall at the foot of the walls, between the ladders and columns and clear of the walking route.
	for bank: Array in [
		# wall's foot (middle of the bank), length, depth, height, the way the wall faces, planks, slabs
		[Vector3(-1.7, -DEPTH, BASIN_Z), 5.2, 1.35, 0.75, 180.0, 9, 6],
		[Vector3(3.2, -DEPTH, -BASIN_Z), 4.2, 1.1, 0.5, 0.0, 5, 3],
		[Vector3(2.0, 0, HALF_Z - 0.03), 3.3, 1.1, 0.45, 180.0, 4, 3],
	]:
		_bank(props, bank)
	# Litter: crumbs, chips and a few bigger pieces, lying mostly in the soil at the walls and in the corners.
	_rubble(props, "LitterBasin", Vector3(0, -DEPTH, 0), Vector2(15.9, 5.9), 0.01, 16000, 21, 0.2, 0.3, ^"../DriftBasin")
	_rubble(props, "LitterDeckSouth", Vector3(0, 0, 4.66), Vector2(23.8, 2.5), 0.008, 10000, 22, 0.16, 0.3, ^"../DriftDeck")
	_rubble(props, "LitterDeckNorth", Vector3(0, 0, -4.66), Vector2(23.8, 2.5), 0.008, 10000, 23, 0.16, 0.3, ^"../DriftDeck")
	# Fallen wall tile, plaster and brick lying loose on the open floor, in drifts with bare tile between them.
	_loose_shards(props, "ScatterBasin", Vector3(0, -DEPTH, 0), Vector2(15.6, 5.6), 2600, 24)
	_deck_shards(props, "ScatterDeckSouth", Vector3(0, 0, 4.4), Vector2(23.6, 2.6), 4500, 24)
	_deck_shards(props, "ScatterDeckNorth", Vector3(0, 0, -4.4), Vector2(23.6, 2.6), 4500, 25)
	_drifts(props)
	load("res://slices/pool/pool_litter.gd").build(props, _add, DEBRIS_WETNESS, DRESSING)
	_dress()


## Camera path keys: name, where the camera is, what it looks at.
const FLYTHROUGH := [
	["k1_entrance", Vector3(-15.6, 1.65, -1.0), Vector3(0, 2.2, 0.5)],
	["k2_doorway", Vector3(-11.4, 1.7, -1.0), Vector3(0, 2.0, -3.0)],
	["k3_sunlight", Vector3(-10.2, 1.9, -2.6), Vector3(3, 2.6, 6)],
	["k4_over_basin", Vector3(-2.0, 3.2, 0.0), Vector3(8, 0.0, 2)],
	["k5_shadows", Vector3(4.5, 1.9, 4.4), Vector3(-3, 1.6, -6)],
	["k6_basin_backlit", Vector3(2.5, -0.2, -2.0), Vector3(-1.0, 2.6, 6.0)],
]

## The trailer's shots: name, cruise speed (m/s), length in seconds (0: the speed decides; above 0 it replaces the
## speed), the shot this one is another take of ("": a shot of its own), keys. A key: name, where the camera is,
## what it looks at, fov in degrees, focus distance in metres and seconds held on the key (0: the key does not set it).
const TRAILER := [
	["s1_push_in", 0.8, 5.0, "", [
		["a_corridor", Vector3(-15.6, 1.65, -1.0), Vector3(0, 2.2, 0.5), 38.0, 0.0, 0.0],
		["b_doorway", Vector3(-12.6, 1.65, -1.0), Vector3(0, 2.0, 0.5), 62.0, 0.0, 0.0]]],
	["s2_focus_pull", 0.25, 5.15, "", [
		["a_duck", Vector3(1.6, -1.5, 0.4), Vector3(0.6, -1.65, -0.4), 40.0, 1.3, 1.0],
		["b_hall", Vector3(2.2, -1.4, 0.9), Vector3(-6.0, 1.5, -3.0), 40.0, 9.0, 0.0]]],
	["s3_rise", 0.6, 5.0, "", [
		["a_basin", Vector3(5.0, -0.2, -2.0), Vector3(-1.0, 2.6, 6.0), 68.0, 0.0, 0.0],
		["b_deck", Vector3(3.5, 1.6, -3.2), Vector3(-1.0, 2.4, 6.0), 48.0, 0.0, 0.0]]],
	["s3_descend", 0.6, 6.0, "s3_rise", [
		["a_high", Vector3(-2.0, 3.2, 0.0), Vector3(0.6, -1.65, -0.4), 50.0, 0.0, 0.0],
		["b_low", Vector3(2.5, 1.0, -1.3), Vector3(0.6, -1.65, -0.4), 50.0, 0.0, 0.0]]],
	["s4_sunlight", 0.6, 5.0, "", [
		["a_window_side", Vector3(-10.2, 1.9, -2.6), Vector3(3, 2.6, 6), 55.0, 0.0, 0.0],
		["b_over_deck", Vector3(-6.1, 2.55, -2.2), Vector3(3, 2.6, 6), 55.0, 0.0, 0.0]]],
	["s5_shadows", 0.6, 4.85, "", [
		["a_far_corner", Vector3(4.5, 1.9, 4.4), Vector3(-3, 1.6, -6), 45.0, 0.0, 0.0],
		["b_to_basin", Vector3(3.5, 1.06, 1.84), Vector3(-3, 1.6, -6), 45.0, 0.0, 0.0]]],
	["s6_pull_back", 0.8, 5.0, "", [
		["a_doorway", Vector3(-12.6, 1.65, -1.0), Vector3(0, 2.0, 0.5), 62.0, 0.0, 0.0],
		["b_corridor", Vector3(-15.6, 1.65, -1.0), Vector3(0, 2.2, 0.5), 38.0, 0.0, 1.0]]],
]

## The hall leaks: its debris is soaked (0 dry, 1 dripping).
const DEBRIS_WETNESS := 0.5

## Handheld shots of the trailer: degrees the aim wanders (camera_path.gd's `shake`).
const TRAILER_SHAKE := {"s5_shadows": 0.4}

## Set dressing from photographed CC0 models (Poly Haven, aaa_assets.json): what a pool left for years
## collects. Each entry: model, position, yaw degrees, and an optional tip (degrees about X, then Z).
const DRESSING := [
	["lifebuoy", Vector3(-6.5, 0.0, 4.3), 20.0],
	["plastic_monobloc_chair_01", Vector3(-9.6, 0.0, 4.6), 32.0],
	["plastic_monobloc_chair_01", Vector3(2.4, 0.0, -4.3), 110.0, Vector2(0.0, 88.0)],
	["old_tyre", Vector3(3.0, -DEPTH, 1.6), 0.0, Vector2(90.0, 0.0)],
	["metal_trash_can", Vector3(-10.9, 0.0, -5.3), 0.0],
	["trashbag", Vector3(-6.8, -DEPTH, -2.4), 15.0],
	["trashbag", Vector3(-6.1, -DEPTH, -2.6), 140.0],
	["trashbag", Vector3(-7.3, -DEPTH, -1.8), 260.0],
	["plastic_crate_03", Vector3(9.8, 0.0, 4.8), 12.0],
	["plastic_crate_03", Vector3(9.4, 0.0, 4.2), 71.0],
	["wooden_crate_01", Vector3(10.6, 0.0, -4.7), 8.0],
	["cardboard_box_01", Vector3(-1.2, -DEPTH, 2.2), 40.0, Vector2(0.0, 20.0)],
	["cardboard_box_01", Vector3(6.1, 0.0, 4.5), 300.0],
	["WetFloorSign_01", Vector3(-8.6, 0.0, -3.7), 200.0],
	["rubber_duck_toy", Vector3(0.6, -DEPTH, -0.4), 75.0],
	["plastic_bottle_gallon", Vector3(4.6, -DEPTH, -1.9), 10.0, Vector2(90.0, 0.0)],
	["wooden_ladder", Vector3(-2.0, 0.0, -5.55), 0.0, Vector2(-14.0, 0.0)],
	["Barrel_02", Vector3(11.0, 0.0, 4.9), 0.0],
	["cement_bag", Vector3(5.2, 0.0, -5.3), 25.0],
	["cement_bag", Vector3(5.6, 0.0, -4.9), 80.0],
	["painted_wooden_bench", Vector3(-5.0, 0.0, 5.3), 180.0],
	["rubber_boots", Vector3(8.9, 0.0, -3.5), 140.0],
	["shrub_04", Vector3(11.1, 0.0, 5.4), 0.0],
	["fern_02", Vector3(-9.0, 0.0, 5.6), 0.0],
	["fern_02", Vector3(1.1, 0.0, 5.65), 120.0],
	["fern_02", Vector3(7.3, -DEPTH, 2.75), 40.0],
	["SchoolChair_01", Vector3(-4.2, -DEPTH, 0.9), 200.0, Vector2(0.0, 82.0)],
	["SchoolChair_01", Vector3(-9.9, 0.0, -4.4), 65.0],
	["dirty_football", Vector3(1.9, -DEPTH, 1.3), 0.0],
	["compost_bag_02", Vector3(-10.6, 0.0, 4.9), 30.0],
	["compost_bag_02", Vector3(8.2, 0.0, -5.3), 300.0],
	["dry_branches_medium_01", Vector3(-1.0, -DEPTH, -1.9), 40.0],
	["dry_branches_medium_01", Vector3(3.6, 0.0, 5.3), 160.0],
	["Lantern_01", Vector3(-6.3, 0.0, 4.9), 15.0],
]


## Swimming-gala bunting left up when the baths closed: three runs across the hall under the vault.
const BUNTING := [
	[Vector3(-11.6, 6.4, -5.7), Vector3(3.5, 6.6, 5.7), 1.1, 11],
	[Vector3(-2.5, 6.3, -5.7), Vector3(11.6, 6.5, 5.7), 1.0, 12],
	[Vector3(-11.6, 5.9, 2.5), Vector3(11.6, 6.0, -1.5), 1.4, 13],
]


## Tags sprayed after the baths closed (made by `aaa decal`): [texture, centre on the wall, wall normal
## pointing into the room, width and height in metres].
const GRAFFITI := [
	["kaos", Vector3(-3.6, -0.95, BASIN_Z), Vector3(0, 0, -1), Vector2(3.2, 1.6)],
	["zeph", Vector3(2.2, -0.95, -BASIN_Z), Vector3(0, 0, 1), Vector2(3.4, 1.7)],
	["drift", Vector3(-5.6, -1.0, -BASIN_Z), Vector3(0, 0, 1), Vector2(2.4, 1.2)],
	["rust", Vector3(BASIN_X, -0.9, 0.6), Vector3(-1, 0, 0), Vector2(3.0, 1.5)],
	["vexa", Vector3(-HALF_X, 1.15, 3.6), Vector3(1, 0, 0), Vector2(3.6, 1.8)],
	["nomad", Vector3(7.0, 1.1, -HALF_Z), Vector3(0, 0, 1), Vector2(3.0, 1.5)],
]


## Old notices left on the walls (textures from `aaa poster`): [name, centre on the wall face, wall normal into the
## room, size (w, h) in metres, enamel (glossy) or paper (matte)]. Paper posters and enamel signs at eye height.
const POSTERS := [
	["gala", Vector3(10.4, 1.75, -HALF_Z), Vector3(0, 0, 1), Vector2(0.55, 0.78), false],
	["lessons", Vector3(-3.4, 1.75, -HALF_Z), Vector3(0, 0, 1), Vector2(0.55, 0.78), false],
]


func _build_posters() -> void:
	var group := _group("Posters")
	for entry: Array in POSTERS:
		var decal := Decal.new()
		decal.name = "poster_%s" % entry[0]
		decal.texture_albedo = load("res://decals/poster_%s.png" % entry[0])
		# Paper and enamel cover the tiles: a flat normal hides the grout, and the surface has its own roughness.
		decal.texture_normal = load("res://decals/flat_normal.png")
		decal.texture_orm = load("res://decals/%s_orm.png" % ("enamel" if entry[4] else "paper"))
		var normal: Vector3 = entry[2]
		var along := Vector3.UP.cross(normal).normalized()
		# A Decal projects down its local -Y: point +Y out of the wall. Thin, so props near the wall stay clean.
		decal.transform = Transform3D(Basis(along, normal, along.cross(normal)), entry[1])
		var extent: Vector2 = entry[3]
		decal.size = Vector3(extent.x, 0.3, extent.y)
		decal.normal_fade = 0.5
		decal.upper_fade = 0.05
		decal.lower_fade = 0.05
		_add(group, decal)


func _build_graffiti() -> void:
	var group := _group("Graffiti")
	for entry: Array in GRAFFITI:
		var decal := Decal.new()
		decal.name = "graffiti_%s" % entry[0]
		decal.texture_albedo = load("res://decals/graffiti_%s.png" % entry[0])
		var normal: Vector3 = entry[2]
		var along := Vector3.UP.cross(normal).normalized()
		# A Decal projects down its local -Y: point +Y out of the wall.
		decal.transform = Transform3D(Basis(along, normal, along.cross(normal)), entry[1])
		var extent: Vector2 = entry[3]
		decal.size = Vector3(extent.x, 0.5, extent.y)
		decal.normal_fade = 0.5
		decal.upper_fade = 0.05
		decal.lower_fade = 0.05
		decal.albedo_mix = 0.92
		_add(group, decal)


## Damage scattered by AaaDecalScatter (textures from `aaa stain` and `aaa crack`): [name, texture names, group
## whose meshes it dresses, surfaces, box centre, box size, count, width range in metres, spacing, upright, seed,
## least face area (half the smallest decal, so wall ends at corners take none)].
## The box stops just past the inner wall faces (6.0 and 12.0 from the centre), so the outside stays clean.
const DECALS := [
	# Leaks under the windows and the roof, running down the wall.
	["stains", ["stain_1", "stain_2", "stain_3", "stain_4"], "Hall/Walls", AaaDecalScatter.Surfaces.WALLS,
		Vector3(0, 3.5, 0), Vector3(24.1, 2.0, 12.1), 10, Vector2(1.2, 2.2), 2.5, true, 41, 0.72],
	["wall_cracks", ["crack_1", "crack_2", "crack_3"], "Hall/Walls", AaaDecalScatter.Surfaces.WALLS,
		Vector3(0, 1.6, 0), Vector3(24.1, 2.6, 12.1), 12, Vector2(0.6, 1.4), 1.5, false, 42, 0.18],
	["floor_cracks", ["crack_1", "crack_2", "crack_3"], "Floors", AaaDecalScatter.Surfaces.FLOORS,
		Vector3(0, 0, 0), Vector3(24.1, 0.4, 12.1), 10, Vector2(0.8, 1.8), 1.5, false, 43, 0.32],
]


func _build_decals() -> void:
	var group := _group("Decals")
	for entry: Array in DECALS:
		var scatter := AaaDecalScatter.new()
		scatter.name = entry[0]
		var textures: Array[Texture2D] = []
		for texture: String in entry[1]:
			textures.append(load("res://decals/%s.png" % texture))
		scatter.textures = textures
		scatter.surfaces = entry[3]
		scatter.position = entry[4]
		scatter.region = entry[5]
		scatter.count = entry[6]
		scatter.width_range = entry[7]
		scatter.spacing = entry[8]
		scatter.upright = entry[9]
		scatter.scatter_seed = entry[10]
		scatter.min_face_area = entry[11]
		# The walls' windows, mouldings and tiles leave room for 3 of the 10 stains if none may be cut. The approved
		# pictures have all of them, so the pool keeps its places until it is dressed and approved again.
		scatter.avoid_seams = false
		_add(group, scatter)
		scatter.target = NodePath("../../%s" % entry[2])  # Pool/Decals/<scatter> to Pool/<group>


func _build_bunting() -> void:
	var group := _group("Bunting")
	for entry: Array in BUNTING:
		var line := AaaBunting.new()
		line.name = "bunting_%02d" % group.get_child_count()
		line.start = entry[0]
		line.end = entry[1]
		line.sag = entry[2]
		line.bunting_seed = entry[3]
		_add(group, line)


## Pendant lamps between the trusses, on long cords from the vault's crown (dead: the power is off).
const LAMPS := [Vector3(-6.0, 7.2, 0.4), Vector3(-2.0, 7.0, -0.3), Vector3(2.0, 7.3, 0.2), Vector3(6.0, 6.9, -0.4)]
const LAMP_MODEL := "res://assets/polyhaven/hanging_industrial_lamp/hanging_industrial_lamp_1k.gltf"
const VAULT_CROWN := 9.9


func _hang_lamps(parent: Node3D) -> void:
	if not ResourceLoader.exists(LAMP_MODEL):
		push_warning("missing model %s (run: aaa assets fetch)" % LAMP_MODEL)
		return
	var cord_material := StandardMaterial3D.new()
	cord_material.albedo_color = Color(0.05, 0.05, 0.05)
	cord_material.roughness = 0.6
	for at: Vector3 in LAMPS:
		var lamp: Node3D = (load(LAMP_MODEL) as PackedScene).instantiate()
		lamp.name = "lamp_%02d" % parent.get_child_count()
		lamp.position = at
		lamp.rotation_degrees.y = 37.0 * parent.get_child_count()
		_add(parent, lamp)
		_root.set_editable_instance(lamp, true)
		for mesh in lamp.find_children("*", "GeometryInstance3D", true, false):
			(mesh as GeometryInstance3D).gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		var cord := MeshInstance3D.new()
		cord.name = "cord_%02d" % parent.get_child_count()
		var cylinder := CylinderMesh.new()
		cylinder.top_radius = 0.007
		cylinder.bottom_radius = 0.007
		cylinder.height = VAULT_CROWN - at.y
		cylinder.radial_segments = 6
		cylinder.rings = 1
		cylinder.material = cord_material
		cord.mesh = cylinder
		cord.position = Vector3(at.x, (VAULT_CROWN + at.y) * 0.5, at.z)
		cord.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		_add(parent, cord)


## Scanned clean, but years without a cleaner have dulled them. Smooth plastic seen at a slant mirrors the bright windows
## and reads as a lamp.
const GRIMY: PackedStringArray = ["plastic_monobloc_chair_01", "WetFloorSign_01"]
const GRIME := Color(0.5, 0.47, 0.4)


func _dress() -> void:
	var dressing := _group("Dressing")
	_hang_lamps(dressing)
	for entry: Array in DRESSING:
		var model := String(entry[0])
		var path := "res://assets/polyhaven/%s/%s_1k.gltf" % [model, model]
		if not ResourceLoader.exists(path):
			push_warning("missing model %s (run: aaa assets fetch)" % path)
			continue
		var instance: Node3D = (load(path) as PackedScene).instantiate()
		instance.name = "%s_%02d" % [model, dressing.get_child_count()]
		instance.position = entry[1]
		var tip: Vector2 = entry[3] if entry.size() > 3 else Vector2.ZERO
		instance.rotation_degrees = Vector3(tip.x, float(entry[2]), tip.y)
		_add(dressing, instance)
		# Editable, so the GI override below is saved with the slice.
		_root.set_editable_instance(instance, true)
		# Props take light from the bake's probes and the sun; they move, so they are not in the lightmap.
		for mesh in instance.find_children("*", "GeometryInstance3D", true, false):
			(mesh as GeometryInstance3D).gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		if model in GRIMY:
			for mesh: MeshInstance3D in instance.find_children("*", "MeshInstance3D", true, false):
				_make_grimy(mesh.mesh.surface_get_material(0) as BaseMaterial3D)


func _make_grimy(material: BaseMaterial3D) -> void:
	material.albedo_color = GRIME
	material.metallic = 0.0
	material.metallic_texture = null
	material.metallic_specular = 0.2
	material.roughness = 0.9
	material.roughness_texture = null


## Broken timbers and slabs of tiled screed lying on a heap (addons/aaa_rubble/large_debris.gd). `bounds` keeps them
## out of the walls, in the heap's own X and Z.
func _large_debris(parent: Node3D, node_name: String, heap: NodePath, at: Vector3, footprint: Vector2, bounds: Rect2,
		timbers: int, slabs: int, debris_seed: int) -> void:
	var wood := ShaderMaterial.new()
	wood.shader = load("res://addons/aaa_rubble/rubble_timber.gdshader")
	for map: Array in [["albedo", "diff"], ["normal", "nor_gl"], ["arm", "arm"]]:
		var path := "res://assets/polyhaven/rough_wood/rough_wood_%s_1k.jpg" % map[1]
		if ResourceLoader.exists(path):
			wood.set_shader_parameter("wood_" + String(map[0]), load(path))
	var wreck: Node3D = load("res://addons/aaa_rubble/large_debris.gd").new()
	wreck.name = node_name
	wreck.position = at
	for entry: Array in [["heap", heap], ["footprint", footprint], ["bounds", bounds], ["timber_count", timbers],
			["slab_count", slabs], ["seed", debris_seed], ["timber_material", wood], ["wetness", DEBRIS_WETNESS]]:
		wreck.set(entry[0], entry[1])
	_add(parent, wreck)


## Rebar, twisted sections and sheet on a heap (addons/aaa_rubble/metal_debris.gd): `counts` = bunches of bars, sections,
## sheets. The roof's steel was painted green, the balustrades cream.
func _metal_debris(parent: Node3D, node_name: String, heap: NodePath, at: Vector3, footprint: Vector2, bounds: Rect2,
		counts: Array, debris_seed: int) -> void:
	var steel: Node3D = load("res://addons/aaa_rubble/metal_debris.gd").new()
	steel.name = node_name
	steel.position = at
	for entry: Array in [["heap", heap], ["footprint", footprint], ["bounds", bounds], ["rebar_bunches", counts[0]],
			["section_count", counts[1]], ["sheet_count", counts[2]], ["seed", debris_seed], ["wetness", DEBRIS_WETNESS]]:
		steel.set(entry[0], entry[1])
	_add(parent, steel)


## A bank of rubble against a wall, with its planks and slabs: [middle of the wall's foot, length, depth, height, turn
## (degrees; 0 for a wall on the -Z side), planks, slabs].
func _bank(parent: Node3D, bank: Array) -> void:
	var index := parent.find_children("Bank*", "", false, false).size() + 1
	var size := Vector2(bank[1], bank[2])
	var turn := deg_to_rad(bank[4])
	var at: Vector3 = bank[0] + Basis(Vector3.UP, turn) * Vector3(0, 0, size.y * 0.5)
	var name := "Bank%d" % index
	_rubble(parent, name, at, size, bank[3], roundi(size.x * size.y * bank[3] * 5000.0), 40 + index, 0.42)
	parent.get_node(name).set(&"size_min", 0.03)
	parent.get_node(name).set(&"large_size", 0.24)  # fewer pieces in the shadow pass: the heap below them casts its own
	_large_debris(parent, "Wreck%s" % name, NodePath("../" + name), at, size * Vector2(0.8, 0.8),
			Rect2(-size.x * 0.7, -size.y * 0.5 + 0.02, size.x * 1.4, size.y * 1.6), bank[5], bank[6], 60 + index)
	parent.get_node("Wreck" + name).set(&"timber_length", Vector2(0.6, 2.2))
	_metal_debris(parent, "Steel%s" % name, NodePath("../" + name), at, size * Vector2(0.8, 0.7),
			Rect2(-size.x * 0.7, -size.y * 0.5 + 0.02, size.x * 1.4, size.y * 1.6), [bank[5] / 2, bank[5] / 2, 1], 80 + index)
	for node: Node3D in [parent.get_node(name), parent.get_node("Wreck" + name), parent.get_node("Steel" + name)]:
		node.rotation.y = turn
	parent.get_node(name).set(&"banked", true)


func _rubble(parent: Node3D, node_name: String, at: Vector3, footprint: Vector2, peak: float, count: int,
		pile_seed: int, size_max: float = 0.3, thickness: float = 0.4, soil: NodePath = ^"") -> void:
	var field: Node3D = load("res://addons/aaa_rubble/rubble_field.gd").new()
	var litter := peak < 0.05
	field.name = node_name
	field.position = at
	field.set(&"footprint", footprint)
	field.set(&"peak_height", peak)
	field.set(&"fragment_count", count)
	field.set(&"seed", pile_seed)
	field.set(&"size_max", size_max)
	field.set(&"size_min", 0.01 if litter else 0.02)
	field.set(&"thickness", thickness)
	# Fallen plaster (cream and pale green paint), the hall's green and white tile, brick from behind the plaster and
	# concrete from the deck: each piece cut from its stock, with its finished face and its breaks.
	field.set(&"paint_colors", PackedColorArray([Color(0.76, 0.72, 0.63), Color(0.69, 0.72, 0.64), Color(0.78, 0.76, 0.7)]))
	field.set(&"glaze_colors", PackedColorArray([
		Color(0.5, 0.66, 0.54), Color(0.4, 0.58, 0.5), Color(0.7, 0.71, 0.67), Color(0.64, 0.66, 0.62)]))
	field.set(&"soil", soil)
	field.set(&"wetness", DEBRIS_WETNESS)
	field.set(&"rectangular", litter)
	field.set(&"size_exponent", 2.9 if litter else 2.5)
	field.set(&"concrete_color", Color(0.551, 0.524, 0.484))
	field.set(&"cell_size", 8.0)
	field.set(&"contact_min_size", 0.02 if litter else 0.05)
	field.set(&"spill", 0.08 if litter else 0.05)
	field.set(&"large_size", 0.06 if litter else 0.16)  # from here on they cast shadows
	field.set(&"small_size", 0.025 if litter else 0.06)
	var scans: Array[PackedScene] = []
	for rock: String in ["moon_rock_01", "moon_rock_02", "moon_rock_04"]:
		var scan := "res://assets/polyhaven/%s/%s_1k.gltf" % [rock, rock]
		if ResourceLoader.exists(scan):
			scans.append(load(scan))
	field.set(&"scan_scenes", scans)
	# Thin litter is grit, crumbs of concrete and plaster and tile chips and the odd bit of brick.
	field.set(&"kind_shares", PackedFloat32Array([0.4, 0.3, 0.25, 0.05] if litter else [0.17, 0.3, 0.18, 0.35]))
	field.set(&"patchiness", 0.35 if litter else 0.0)
	# Heaps sit in a bed of their own dust and grit; thin litter is the bed.
	field.set(&"dust_bed", not litter)
	var debris := "res://assets/polyhaven/concrete_debris/concrete_debris_%s_2k.jpg"
	if ResourceLoader.exists(debris % "nor_gl"):
		field.set(&"dust_normal", load(debris % "nor_gl"))
		field.set(&"dust_orm", load(debris % "arm"))
		var kit := ShaderMaterial.new()
		kit.shader = load("res://addons/aaa_rubble/rubble_kit.gdshader")
		kit.set_shader_parameter(&"grain_normal", load(debris % "nor_gl"))
		kit.set_shader_parameter(&"use_grain_normal", true)
		field.set(&"material", kit)
	_add(parent, field)


## Loose pieces a hand to a brick in size over a floor: mostly shards of the walls' tile, pale enough to read against it.
func _loose_shards(parent: Node3D, node_name: String, at: Vector3, area: Vector2, count: int, scatter_seed: int) -> void:
	_rubble(parent, node_name, at, area, 0.01, count, scatter_seed, 0.22)
	var field := parent.get_node(node_name)
	field.set(&"size_min", 0.035)
	field.set(&"size_exponent", 1.9)
	field.set(&"kind_shares", PackedFloat32Array([0.12, 0.26, 0.44, 0.18]))
	field.set(&"glaze_colors", PackedColorArray([Color(0.5, 0.66, 0.54), Color(0.8, 0.8, 0.74), Color(0.74, 0.73, 0.66)]))
	field.set(&"patchiness", 0.45)
	field.set(&"cell_size", 0.0)  # a few dozen draw calls however wide the floor
	field.set(&"wetness", DEBRIS_WETNESS * 0.5)


## The deck's own scatter: flat shards of its pale floor tile, hardly any lumps, clean enough to read on the wet floor.
func _deck_shards(parent: Node3D, node_name: String, at: Vector3, area: Vector2, count: int, scatter_seed: int) -> void:
	_loose_shards(parent, node_name, at, area, count, scatter_seed)
	var field := parent.get_node(node_name)
	field.set(&"size_min", 0.025)
	field.set(&"size_max", 0.12)
	field.set(&"size_exponent", 1.6)
	field.set(&"thickness", 0.3)
	field.set(&"kind_shares", PackedFloat32Array([0.0, 0.05, 0.94, 0.01]))
	field.set(&"glaze_colors", PackedColorArray([Color(0.82, 0.86, 0.85), Color(0.71, 0.77, 0.76), Color(0.5, 0.66, 0.54)]))
	field.set(&"wetness", 0.1)


## Soil and silt banked up against the basin's and the hall's walls and round the heaps (addons/aaa_drift), generated
## when the scene loads. Visual only: the walking route keeps its floor.
func _drifts(parent: Node3D) -> void:
	var soil := ShaderMaterial.new()
	soil.shader = load("res://addons/aaa_drift/drift_soil.gdshader")
	var scan := "res://assets/polyhaven/%s/%s_%s_2k.jpg"
	for layer: Array in [["grit", "brown_mud_rocks_01"], ["dry", "brown_mud_dry"]]:
		for map: Array in [["albedo", "diff"], ["normal", "nor_gl"], ["arm", "arm"], ["height", "disp"]]:
			var path: String = scan % [layer[1], layer[1], map[1]]
			if ResourceLoader.exists(path):
				soil.set_shader_parameter("%s_%s" % [layer[0], map[0]], load(path))
				soil.set_shader_parameter(&"use_scans", true)
	soil.set_shader_parameter(&"wetness", DEBRIS_WETNESS * 0.6)
	var chips := PackedColorArray([Color(0.6, 0.57, 0.5), Color(0.45, 0.55, 0.47), Color(0.5, 0.3, 0.22),
			Color(0.62, 0.62, 0.58), Color(0.42, 0.4, 0.37)])
	const FACE := 5.97  # the hall walls' inner faces
	const END := 11.97
	const COPING := 0.35
	var deck_walls := PackedVector2Array([
		Vector2(-END, -FACE), Vector2(END, -FACE), Vector2(-END, FACE), Vector2(END, FACE),
		Vector2(END, -FACE), Vector2(END, FACE),
		# The door (z = -2 to 0) stays clear.
		Vector2(-END, -FACE), Vector2(-END, -2.1), Vector2(-END, 0.1), Vector2(-END, FACE),
		# Dirt swept against the coping stones, which stand 4 cm proud.
		Vector2(-BASIN_X, -BASIN_Z - COPING), Vector2(BASIN_X, -BASIN_Z - COPING),
		Vector2(-BASIN_X, BASIN_Z + COPING), Vector2(BASIN_X, BASIN_Z + COPING)])
	var deck_weights := PackedFloat32Array([1, 1, 1, 1, 1, 0.6, 0.6])
	for x in range(-8, 9, 4):  # the columns' front faces
		for side: float in [-1.0, 1.0]:
			deck_walls.append_array([Vector2(x - 0.34, side * (HALF_Z - 0.59)), Vector2(x + 0.34, side * (HALF_Z - 0.59))])
			deck_weights.append(0.7)
	for entry: Dictionary in [
		{
			"name": "DriftBasin", "position": Vector3(0, -DEPTH, 0), "size": Vector2(2 * BASIN_X, 2 * BASIN_Z),
			"seed": 51, "peak_height": 0.12, "reach_min": 0.2, "reach_max": 0.9, "patches": 0.3, "gaps": 0.4, "raggedness": 0.75,
			"walls": PackedVector2Array([
				Vector2(-BASIN_X, -BASIN_Z), Vector2(BASIN_X, -BASIN_Z), Vector2(-BASIN_X, BASIN_Z), Vector2(BASIN_X, BASIN_Z),
				Vector2(-BASIN_X, -BASIN_Z), Vector2(-BASIN_X, BASIN_Z), Vector2(BASIN_X, -BASIN_Z), Vector2(BASIN_X, BASIN_Z)]),
			# The heap, the debris models, the bags in the corner and the tyre.
			"mounds": PackedVector4Array([Vector4(-3, -2.0, 1.6, 0.06), Vector4(5, 1, 0.8, 0.04),
				Vector4(1.5, -2.4, 0.8, 0.05), Vector4(-6.7, -2.3, 0.7, 0.05), Vector4(3.0, 1.6, 0.4, 0.03)]),
		},
		{
			"name": "DriftDeck", "position": Vector3.ZERO, "size": Vector2(2 * END, 2 * FACE),
			"seed": 52, "peak_height": 0.1, "reach_min": 0.15, "reach_max": 0.75, "patches": 0.2, "gaps": 0.4, "raggedness": 0.75,
			"walls": deck_walls, "wall_weights": deck_weights,
			"mounds": PackedVector4Array([Vector4(7, -4.7, 1.75, 0.05), Vector4(-11.2, 5.2, 0.8, 0.04)]),
			"holes": [Rect2(-BASIN_X - COPING, -BASIN_Z - COPING, 2 * (BASIN_X + COPING), 2 * (BASIN_Z + COPING))] as Array[Rect2],
		},
	]:
		var drift: Node3D = load("res://addons/aaa_drift/drift_bank.gd").new()
		for key: String in entry:
			drift.set(key, entry[key])
		drift.set(&"material", soil)
		drift.set(&"chip_colors", chips)
		_add(parent, drift)


# --- wear ----------------------------------------------------------------------------------------------

const WEAR := "res://slices/pool/pool_wear.png"


## Geometry-driven wear (addons/aaa_render/wear_volume.gd) over the hall, the corridor and the basin: grime in
## the junctions, run-off below the windows and the skylight, rust below the trusses. The volume is baked from
## the built scene (`aaa wear res://slices/pool/pool.tscn`); rebuild, then rebake, after moving geometry.
func _build_wear() -> void:
	var volume: Node3D = load("res://addons/aaa_render/wear_volume.gd").new()
	volume.name = "Wear"
	volume.position = Vector3(-2.1, 4.3, 0.0)
	volume.set(&"size", Vector3(29.0, 12.6, 12.8))
	volume.set(&"voxel_size", 0.1)
	if ResourceLoader.exists(WEAR):
		volume.set(&"volume", load(WEAR))
	_add(_root, volume)


# --- water ---------------------------------------------------------------------------------------------

## Rain water on the two floors (addons/aaa_water/wetness_map.gd): solved from the built scene into its low spots by
## `aaa wetness res://slices/pool/pool.tscn`; rebuild, then solve again, after moving geometry.
func _build_wetness() -> void:
	_wetness("WetDeck", Vector3.ZERO, Vector2(2.0 * HALF_X, 2.0 * HALF_Z), "tile_floor", 0.9, 1.0)
	var basin := _wetness("WetBasin", Vector3(0.0, -DEPTH, 0.0), Vector2(2.0 * BASIN_X, 2.0 * BASIN_Z), "tile_pool", 0.8, 1.0)
	basin.fall = Vector2(0.0012, 0.0)  # laid to the old drain at the east end


func _wetness(label: String, at: Vector3, size: Vector2, material: String, rainfall: float, strength: float) -> AaaWetnessMap:
	var wetness := AaaWetnessMap.new()
	wetness.name = label
	wetness.position = at
	wetness.size = size
	wetness.rainfall = rainfall
	wetness.strength = strength
	wetness.seed = SEED
	wetness.materials = [load("res://materials/%s.tres" % material)]
	var map := "res://slices/pool/pool_wetness_%s.png" % label.to_snake_case()
	if ResourceLoader.exists(map):
		wetness.map = load(map)
	_add(_root, wetness)
	var leaves := AaaFloatingDebris.new()
	leaves.name = label + "Floating"
	leaves.wetness = NodePath("../" + label)
	leaves.density = 9.0
	leaves.seed = SEED
	_add(_root, leaves)
	return wetness


# --- light ---------------------------------------------------------------------------------------------

func _build_lighting() -> void:
	var lighting := _group("Lighting")

	# A photographed sky (Poly Haven je_gray_02, CC0: low sun through a stand of trees), so the windows show a
	# real exterior and the ambient light has its colours. Rotated so its sun sits where the Sun node shines from.
	var sky_material := PanoramaSkyMaterial.new()
	sky_material.panorama = load(SKY_HDRI)
	sky_material.energy_multiplier = SKY_ENERGY
	var sky := Sky.new()
	sky.sky_material = sky_material
	sky.radiance_size = Sky.RADIANCE_SIZE_256

	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = sky
	environment.sky_rotation = Vector3(0.0, _sky_yaw(), 0.0)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.ambient_light_energy = 0.8
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	environment.tonemap_exposure = 4.0
	environment.tonemap_white = 8.0
	environment.adjustment_enabled = true
	# Contrast is the grade's alone (below). This one works on display values about 0.5: at 1.2 it cut everything under
	# 8 % to black, a tenth of the frame.
	environment.adjustment_saturation = 1.0
	environment.ssao_enabled = true
	environment.ssao_radius = 0.6
	environment.ssao_intensity = 2.0
	environment.ssil_enabled = true
	environment.ssr_enabled = true
	environment.ssr_max_steps = 48
	environment.ssr_fade_in = 0.15
	environment.ssr_fade_out = 2.0
	environment.glow_enabled = true
	# Bloom and thicker fog laid a milky veil over the frame and hid the trees outside the windows.
	environment.glow_intensity = 0.15
	environment.glow_bloom = 0.0
	environment.glow_hdr_threshold = 1.2
	environment.volumetric_fog_enabled = true
	environment.volumetric_fog_density = 0.0016
	# The haze in the shade is lit by the sky: slightly blue. The sun's own shafts bring the warmth.
	environment.volumetric_fog_albedo = Color(0.8, 0.9, 1.0)
	environment.volumetric_fog_anisotropy = 0.35
	environment.volumetric_fog_length = 40.0
	environment.volumetric_fog_gi_inject = 0.4
	environment.volumetric_fog_ambient_inject = 0.08
	var world := WorldEnvironment.new()
	world.name = "WorldEnvironment"
	world.environment = environment
	# Screen-space shafts from the windows and roof holes: the fog's froxels alone blur them into haze.
	var shafts := AaaSunShafts.new()
	shafts.sun_direction = _to_sun()
	shafts.tint = Color(1.0, 0.84, 0.62)
	shafts.intensity = 0.5
	shafts.luminance_threshold = 20.0
	shafts.falloff_radius = 0.9
	# A film camera's half-open shutter, before the lens so its grain stays sharp. Still views are untouched.
	var motion := AaaMotionBlur.new()
	# The grade, set against the reference frames: neutral, slightly blue shadows and golden sunlight (ungraded, the
	# shadows were 2.5 times redder than blue), and the windows brought down so the panes and trees read.
	var grade := AaaGrade.new()
	grade.middle_grey = 0.18 / environment.tonemap_exposure
	grade.contrast = 1.45
	grade.shadow_stops = 0.5
	grade.shadow_tint = Color(0.7, 0.9, 1.0)
	grade.shadow_saturation = 0.55
	grade.midtone_stops = -0.8
	grade.midtone_saturation = 0.9
	grade.highlight_tint = Color(1.0, 0.91, 0.67)
	grade.highlight_saturation = 1.15
	grade.local_highlights = 0.35
	grade.local_shadows = 0.1
	grade.local_detail = 1.15
	# Lens character, kept subtle: a streak only from the sun and the brightest window panes, a fringe of about a
	# pixel at the frame's edge, fine grain.
	var lens := AaaLens.new()
	lens.streak_intensity = 0.3
	lens.streak_threshold = 6.0
	lens.aberration = 0.0015
	lens.grain = 0.04
	# Film look: a red-orange halation round the windows, a gentle vignette (the only one: a second, drawn over
	# the picture, blackened the corners).
	lens.halation_intensity = 0.35
	lens.halation_threshold = 2.0
	lens.vignette = 0.8
	# Auto exposure for the hall: its five views (2 to 6) meter -6.46 to -5.08 (log2 scene light, mean -5.55), the
	# exposure 4.0 above was tuned for them, so -5.55 is the key; the entrance corridor (-11.3) gets the full
	# max_brighten and the view into the sun (view 7, -3.7) -1.5. Measured 2026-12-21 with the capture readout (sky
	# turned to face its Sun, MEDIUM bake), RTX 3080; was -5.3 under the old sky.
	var exposure := AaaAutoExposure.new()
	exposure.key = -5.55
	# The corridor wants +6.2 stops; the default clamp (+1.5) left 91 % of view 1 near-black. +2.5 lifts it and keeps the
	# doorway's detail (+4.5 burnt it out); the corridor's own lights (below) give the walls light, since the exposure
	# alone only brightens the little that is there. Views 2 to 7 want under +1, so they never reach the clamp.
	exposure.max_brighten = 2.5
	var compositor := Compositor.new()
	compositor.compositor_effects = [shafts, exposure, motion, grade, lens]
	world.compositor = compositor
	_add(lighting, world)

	# Late afternoon: the sun 21 degrees up (as in the sky photo), shining in through the +Z windows and along the hall.
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	var to_sun := _to_sun()
	sun.transform = Transform3D(Basis.looking_at(-to_sun), to_sun * 40.0)
	sun.light_color = Color(1.0, 0.84, 0.66)
	sun.light_energy = 8.0
	sun.light_indirect_energy = 1.0
	sun.light_volumetric_fog_energy = 1.0
	sun.light_angular_distance = 0.8
	sun.light_bake_mode = Light3D.BAKE_DYNAMIC
	sun.shadow_enabled = true
	sun.shadow_bias = 0.04
	sun.shadow_normal_bias = 1.2
	sun.shadow_blur = 1.2
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun.directional_shadow_max_distance = 45.0
	_add(lighting, sun)

	# Stained glass in every sun-side window, in turn: images colour the glass, the bake's light through it and the
	# sunlight it lets in (addons/aaa_render/stained_glass.gd; images from `aaa glass --seed 3`, 4 and 5).
	var stained: Node3D = load("res://addons/aaa_render/stained_glass.gd").new()
	stained.name = "StainedGlass"
	_add(lighting, stained)
	var windows: Array[NodePath] = []
	for bay: Node3D in _root.get_node("Hall/Walls").get_children():
		if String(bay.name).begins_with("window") and is_equal_approx(bay.position.z, HALF_Z):
			windows.append(stained.get_path_to(bay))
	stained.set(&"windows", windows)
	stained.set(&"sun", stained.get_path_to(sun))
	var images: Array[Texture2D] = []
	for flower: String in ["violet", "rose", "blue"]:
		images.append(load("res://textures/glass/iris_%s.png" % flower))
	stained.set(&"images", images)

	var lightmap := LightmapGI.new()
	lightmap.name = "LightmapGI"
	lightmap.quality = LightmapGI.BAKE_QUALITY_MEDIUM
	lightmap.bounces = 4
	lightmap.texel_scale = 0.5  # 10 cm a texel on the hall kit; coarser bakes smear light down the window walls
	lightmap.max_texture_size = 4096
	lightmap.use_denoiser = true
	lightmap.interior = false
	lightmap.environment_mode = LightmapGI.ENVIRONMENT_MODE_SCENE
	lightmap.generate_probes_subdiv = LightmapGI.GENERATE_PROBES_SUBDIV_16
	if ResourceLoader.exists(OUT.get_basename() + ".lmbake"):
		lightmap.light_data = load(OUT.get_basename() + ".lmbake")
	# The editor bakes everything under the LightmapGI's parent, so it must sit directly under the root.
	_add(_root, lightmap)

	_probe(lighting, "HallProbe", Vector3(0, 3.5, 0), Vector3(24, 7, 12))
	_probe(lighting, "BasinProbe", Vector3(0, -0.85, 0), Vector3(16, 1.9, 6))
	_probe(lighting, "CorridorProbe", Vector3(-14.3, 2, -1), Vector3(4, 4, 2))

	# The corridor's own light: the hall's bounce spilling in through the door (warm, from the doorway), dynamic and
	# shadowed, so the walls stop it. It is a stand-in (group "stand_in_light"), kept after the 2026-12-22 rebake: with
	# the baked light alone the auto exposure lifts the corridor until the doorway burns out (docs/COMMANDS.md).
	var spill := OmniLight3D.new()
	spill.name = "CorridorSpill"
	spill.position = Vector3(-12.6, 1.5, -1.0)
	spill.light_color = Color(1.0, 0.78, 0.55)
	spill.light_energy = 1.6
	spill.omni_range = 5.0
	spill.omni_attenuation = 2.0
	spill.shadow_enabled = true
	spill.light_bake_mode = Light3D.BAKE_DISABLED
	spill.add_to_group(&"stand_in_light", true)
	_add(lighting, spill)

	# Two work lamps the breaker box switches: dynamic lights, off at the start and never baked.
	for x: float in [-4.0, 4.0]:
		var lamp := OmniLight3D.new()
		lamp.name = "WorkLamp%s" % ("West" if x < 0 else "East")
		lamp.position = Vector3(x, 5.6, 0)
		lamp.light_color = Color(1.0, 0.82, 0.62)
		lamp.light_energy = 3.0
		lamp.omni_range = 14.0
		lamp.shadow_enabled = true
		lamp.light_bake_mode = Light3D.BAKE_DISABLED
		lamp.visible = false
		_add(lighting, lamp)
		var bulb := MeshInstance3D.new()
		bulb.name = "Bulb"
		var sphere := SphereMesh.new()
		sphere.radius = 0.07
		sphere.height = 0.14
		var glow := StandardMaterial3D.new()
		glow.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		glow.albedo_color = Color(4.0, 3.2, 2.2)
		sphere.material = glow
		bulb.mesh = sphere
		bulb.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		bulb.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_add(lamp, bulb)

	# No ground plane outside: the sky photo has its own ground (a plane at deck level also cut through the
	# drained basin).


func _probe(parent: Node3D, probe_name: String, at: Vector3, size: Vector3) -> void:
	var probe := ReflectionProbe.new()
	probe.name = probe_name
	probe.position = at
	probe.size = size
	probe.box_projection = true
	probe.enable_shadows = true
	probe.update_mode = ReflectionProbe.UPDATE_ONCE
	probe.ambient_mode = ReflectionProbe.AMBIENT_DISABLED
	probe.max_distance = 40.0
	_add(parent, probe)


# --- gameplay and test fixtures ------------------------------------------------------------------------

func _build_gameplay() -> void:
	var breaker := _place(_root, "breaker_box", Vector3(-HALF_X + 0.012, 1.4, -4), 90)
	breaker.name = "Breaker"
	breaker.set_script(load("res://slices/pool/breaker.gd"))
	breaker.set("lamps", [NodePath("../Lighting/WorkLampWest"), NodePath("../Lighting/WorkLampEast")] as Array[NodePath])

	var spawn := Marker3D.new()
	spawn.name = "Spawn"
	spawn.position = Vector3(-15.3, 0.05, -1)
	spawn.rotation_degrees.y = -90.0  # facing +X, into the hall
	_add(_root, spawn)

	var player: Node3D = (load("res://player/player.tscn") as PackedScene).instantiate()
	player.position = spawn.position
	_add(_root, player)

	var views := _group("Views")
	_view(views, "view_1_entrance", Vector3(-15.6, 1.65, -1.0), Vector3(0, 2.2, 0.5))
	_view(views, "view_2_sunlight", Vector3(-10.9, 1.75, -2.7), Vector3(4, 2.3, 1.6))
	_view(views, "view_3_shadows", Vector3(5.8, 1.75, 4.2), Vector3(-6, 1.9, -4.2))
	_view(views, "view_4_wet_tile", Vector3(-5.0, 0.55, 4.0), Vector3(6, 0.0, 5.2))
	_view(views, "view_5_reflections", Vector3(-5.5, -0.75, -1.6), Vector3(6, -0.6, 2.6))
	_view(views, "view_6_materials", Vector3(9.6, 1.25, -4.3), Vector3(11.0, 1.5, -6.0))
	_view(views, "view_7_backlit", Vector3(5.0, -0.2, -2.6), Vector3(-1.0, 2.6, 6.0))

	# A fly-through for trailers and footage: in at the entrance, along the sunlit side, over the basin, round to
	# the shadowed corner and down into the basin looking back at the light (`aaa playtest --camera-path`).
	var flythrough := Node3D.new()
	flythrough.name = "flythrough"
	flythrough.set_script(load("res://addons/aaa_cinematics/camera_path.gd"))
	_add(views, flythrough)
	for key: Array in FLYTHROUGH:
		var pose := Node3D.new()
		pose.name = key[0]
		_add(flythrough, pose)
		pose.look_at_from_position(key[1], key[2])

	# A trailer: six shots with cuts between them (camera_sequence.gd), 30 s in all. A 5 s push in from the
	# corridor that widens the lens, a second held on the duck on the basin floor and a focus pull from it to the
	# hall, a rise out of the basin tightening the lens, a drift along the sunlit windows, one out of the dark far
	# corner, and the push in backwards, ending on a second's hold. s3_descend is a second take of the rise: down
	# over the basin to the duck.
	var trailer := Node3D.new()
	trailer.name = "trailer"
	trailer.set_script(load("res://addons/aaa_cinematics/camera_sequence.gd"))
	_add(views, trailer)
	for shot: Array in TRAILER:
		var path := Node3D.new()
		path.name = shot[0]
		path.set_script(load("res://addons/aaa_cinematics/camera_path.gd"))
		path.set(&"speed", shot[1])
		path.set(&"seconds", shot[2])
		path.set(&"shake", TRAILER_SHAKE.get(shot[0], 0.0))
		if shot[3] != "":
			path.set_meta(&"take_of", shot[3])
		_add(trailer, path)
		for key: Array in shot[4]:
			var pose := Node3D.new()
			pose.name = key[0]
			_add(path, pose)
			pose.look_at_from_position(key[1], key[2])
			if key[3] > 0.0:
				pose.set_meta(&"fov", key[3])
			if key[4] > 0.0:
				pose.set_meta(&"focus", key[4])
			if key[5] > 0.0:
				pose.set_meta(&"hold", key[5])

	# Thresholds the seam test crosses: the camera 10 um either side must see the same frame.
	var seams := _group("Seams")
	_seam(seams, "seam_entrance_door", Vector3(-HALF_X - WALL_OFFSET, 1.6, -1), -90.0)

	var route := Node3D.new()
	route.name = "walkthrough"
	_add(_root, route)
	route.add_to_group(&"aaa_route", true)
	_checkpoint(route, "c01_corridor", Vector3(-13.2, 0, -1))
	_checkpoint(route, "c02_doorway", Vector3(-11.2, 0, -1))
	var at_breaker := _checkpoint(route, "c03_breaker", Vector3(-11.1, 0, -4))
	at_breaker.set_meta(&"aaa_face", Vector3(-HALF_X, 1.4, -4))
	at_breaker.set_meta(&"aaa_action", &"interact")
	at_breaker.set_meta(&"aaa_expect", {"breaker.on": true, "breaker.lamps_lit": 2})
	_checkpoint(route, "c04_north_deck", Vector3(-9.6, 0, -4.4))
	# Round the edge of the changing cubicles' open door (build_hall.gd), then back behind the next gallery column.
	_checkpoint(route, "c04a_open_door", Vector3(-4.65, 0, -3.9))
	_checkpoint(route, "c04b_column", Vector3(-4.6, 0, -4.7))
	_checkpoint(route, "c05_north_east", Vector3(11.2, 0, -4.4))
	_checkpoint(route, "c06_south_east", Vector3(11.2, 0, 3.75))
	_checkpoint(route, "c07_south_west", Vector3(-9.8, 0, 3.75))
	_checkpoint(route, "c08_steps_top", Vector3(-9.2, 0, -2))
	_checkpoint(route, "c09_basin_west", Vector3(-4.6, -DEPTH, -2))
	_checkpoint(route, "c10_basin_middle", Vector3(1.5, -DEPTH, 0.6))

	var layer := CanvasLayer.new()
	layer.name = "PauseScreen"
	var dim := ColorRect.new()
	dim.name = "Dim"
	dim.color = Color(0, 0, 0, 0.55)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var label := Label.new()
	label.name = "Label"
	label.text = "PAUSED"
	label.add_theme_font_size_override(&"font_size", 48)
	label.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	_add(_root, layer)
	_add(layer, dim)
	_add(layer, label)


func _view(parent: Node3D, view_name: String, from: Vector3, target: Vector3) -> void:
	var camera := Camera3D.new()
	camera.name = view_name
	camera.fov = 68.0
	camera.near = 0.05
	camera.far = 200.0
	camera.transform = Transform3D(Basis.looking_at(target - from), from)
	_add(parent, camera)
	camera.add_to_group(&"aaa_view", true)


func _seam(parent: Node3D, seam_name: String, at: Vector3, yaw_degrees: float) -> void:
	var marker := Marker3D.new()
	marker.name = seam_name
	marker.position = at
	marker.rotation_degrees.y = yaw_degrees  # crossing direction is the marker's -Z
	_add(parent, marker)
	marker.add_to_group(&"aaa_seam", true)


func _checkpoint(route: Node3D, checkpoint_name: String, at: Vector3) -> Marker3D:
	var marker := Marker3D.new()
	marker.name = checkpoint_name
	marker.position = at
	_add(route, marker)
	return marker


# --- audio -------------------------------------------------------------------------------------------------

func _build_audio() -> void:
	var audio := _group("Audio")
	var director := Node.new()
	director.name = "Director"
	director.set_script(load("res://addons/aaa_audio/audio_director.gd"))
	_add(audio, director)
	# The hall rings (big, hard, half-open roof); the corridor is small and dead; the basin floor is wet.
	_zone(audio, "Hall", Vector3(0, 3.5, 0), Vector3(2 * HALF_X + 0.3, 8, 2 * HALF_Z + 0.3), "tile",
			"res://audio/ambience/hull_resonance_wind_loop.ogg", -16.0, [0.9, 0.25, 0.35])
	_zone(audio, "Corridor", Vector3(-14.2, 2, -1), Vector3(4.2, 4, 2), "tile",
			"res://audio/ambience/ventilation_shaft_loop.ogg", -20.0, [0.3, 0.7, 0.12])
	# Its top stays under the lowest stair, which is dry.
	var puddle := _zone(audio, "BasinWater", Vector3(0, -DEPTH + 0.05, 0), Vector3(2 * BASIN_X, 0.5, 2 * BASIN_Z),
			"water", "", 0.0, [0.0, 0.0, 0.0])
	puddle.set(&"priority", 1)
	puddle.set(&"for_listener", false)

	# The odd sound of a place nobody looks after: drips into the basin water, the roof creaking now and then.
	_scatter(audio, "Drips", Vector3(0, -DEPTH + 0.1, 0), Vector3(2 * BASIN_X - 1, 0.2, 2 * BASIN_Z - 1),
			"res://slices/pool/audio/drips.tres", 3.0, 9.0)
	_scatter(audio, "Creaks", Vector3(0, 7.0, 0), Vector3(2 * HALF_X, 0.5, 2 * HALF_Z),
			"res://slices/pool/audio/creaks.tres", 12.0, 30.0)

	var steps := Node3D.new()
	steps.name = "Footsteps"
	steps.set_script(load("res://addons/aaa_audio/footsteps.gd"))
	var sets: Dictionary[String, Resource] = {}
	for key: String in ["tile", "tile/run", "tile/land", "water"]:
		sets[key] = load("res://slices/pool/audio/steps_%s.tres" % key.replace("/", "_"))
	steps.set(&"sets", sets)
	steps.set(&"default_surface", "tile")
	_add(_root.get_node(^"Player"), steps)


func _zone(parent: Node3D, zone_name: String, at: Vector3, size: Vector3, surface: String, ambience: String,
		ambience_db: float, reverb: Array[float]) -> Node3D:
	var zone := Node3D.new()
	zone.name = zone_name
	zone.set_script(load("res://addons/aaa_audio/audio_zone.gd"))
	zone.position = at
	zone.set(&"size", size)
	zone.set(&"surface", surface)
	if not ambience.is_empty():
		zone.set(&"ambience", load(ambience))
		zone.set(&"ambience_db", ambience_db)
	zone.set(&"reverb_room_size", reverb[0])
	zone.set(&"reverb_damping", reverb[1])
	zone.set(&"reverb_wet", reverb[2])
	_add(parent, zone)
	return zone


func _scatter(parent: Node3D, scatter_name: String, at: Vector3, size: Vector3, sounds: String, every_min: float,
		every_max: float) -> void:
	var scatter := Node3D.new()
	scatter.name = scatter_name
	scatter.set_script(load("res://addons/aaa_audio/one_shot_scatter.gd"))
	scatter.position = at
	scatter.set(&"size", size)
	scatter.set(&"sounds", load(sounds))
	scatter.set(&"interval_min", every_min)
	scatter.set(&"interval_max", every_max)
	scatter.set(&"rng_seed", SEED)
	_add(parent, scatter)


# --- helpers -------------------------------------------------------------------------------------------

func _group(group_name: String) -> Node3D:
	var node := Node3D.new()
	node.name = group_name
	_add(_root, node)
	return node


func _place(parent: Node3D, module: String, at: Vector3, yaw_degrees: float = 0.0) -> Node3D:
	if not _kit.has(module):
		_kit[module] = load(KIT % module)
	var instance: Node3D = _kit[module].instantiate()
	instance.position = at
	instance.rotation_degrees.y = yaw_degrees
	_add(parent, instance)
	instance.name = "%s_%03d" % [module, parent.get_child_count()]
	return instance


func _add(parent: Node, node: Node) -> void:
	parent.add_child(node)
	node.owner = _root


func _count(node: Node) -> int:
	var total := 1
	for child in node.get_children():
		total += _count(child)
	return total
