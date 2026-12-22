extends RefCounted
## The paper of the litter kit: office sheets (flat, curled, crumpled and opened again, balled up, sodden), newspaper
## spreads and small scraps. Folding is done by reflection (litter_mesh.gd), so creases are straight and sharp.
## Vertex colour r tells the shader what is printed: 0 whatever the piece's random says, else a layer of
## litter_print.gd plus one, in steps of LAYER_STEP.

const LitterMesh := preload("res://addons/aaa_litter/litter_mesh.gd")
const A4 := Vector2(0.21, 0.297)
## A newspaper opened out (two pages).
const SPREAD := Vector2(0.58, 0.40)
const LAYER_STEP := 1.0 / 16.0
const NEWS := Color(LAYER_STEP, 0.0, 0.0)
## A sheet of another thickness of the same paper, so its corners are not smoothed with the first's.
const NEWS_UNDER := Color(LAYER_STEP, 1.0, 0.0)


static func sheets(seed: int) -> Array[ArrayMesh]:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	return [_flat(rng, 2), _flat(rng, 4), _curled(rng, 0.0), _curled(rng, 0.7), _creased(rng, 9, 0.17),
			_creased(rng, 12, 0.27), _ball(rng, 0.036), _ball(rng, 0.044), _sodden(rng, A4, Color.BLACK)]


## Which of `sheets` stand up from the floor enough to need a dark contact under them.
static func is_ball(index: int) -> bool:
	return index == 6 or index == 7


## The one sheet of `sheets` that lies stuck to the floor; wet litter is mostly this.
static func sodden_index() -> int:
	return 8


static func newspapers(seed: int) -> Array[ArrayMesh]:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed + 101
	return [_spread(rng, false), _spread(rng, true), _news_crumpled(rng), _sodden(rng, SPREAD * Vector2(0.5, 1.0), NEWS)]


## Torn-off bits, a unit across.
static func scraps(seed: int) -> Array[ArrayMesh]:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed + 202
	var made: Array[ArrayMesh] = []
	for variant in 4:
		var outline := PackedVector3Array()
		var uv := PackedVector2Array()
		var sides := rng.randi_range(6, 9)
		var longer := rng.randf_range(0.5, 0.9)
		for i in sides:
			var arm := Vector2.from_angle(TAU * (i + rng.randf_range(-0.3, 0.3)) / sides) * rng.randf_range(0.32, 0.5)
			arm.y *= longer
			outline.append(Vector3(arm.x, 0.0, arm.y))
			uv.append(arm * 0.25 + Vector2(0.5, 0.5))
		var piece := LitterMesh.new()
		piece.add(outline, uv)
		for i in 3:
			piece.fold(_crease(rng, 0.25, rng.randf_range(0.08, 0.3)))
		piece.settle()
		made.append(piece.commit(0.3))
	return made


## A plane that puts one crease across a sheet lying flat; the crease turns by twice `angle` (radians).
static func _crease(rng: RandomNumberGenerator, reach: float, angle: float) -> Plane:
	var way := Vector2.from_angle(rng.randf() * TAU)
	var normal := Vector3(way.x * sin(angle), cos(angle) * (1.0 if rng.randf() < 0.5 else -1.0), way.y * sin(angle))
	var through := Vector3(rng.randf_range(-reach, reach), 0.0, rng.randf_range(-reach, reach))
	return Plane(normal, through)


static func _undulate(piece: LitterMesh, rng: RandomNumberGenerator, height: float, per_meter: float) -> void:
	var noise := FastNoiseLite.new()
	noise.seed = rng.randi()
	noise.frequency = per_meter
	noise.fractal_octaves = 2
	piece.warp(func(p: Vector3) -> Vector3: return p + Vector3(0.0, noise.get_noise_2d(p.x, p.z) * height, 0.0))


## Rolls what lies past `from` along `way` up and over, tighter towards its edge.
static func _roll(piece: LitterMesh, way: Vector2, from: float, radius: float) -> void:
	piece.warp(func(p: Vector3) -> Vector3:
		var along := p.x * way.x + p.z * way.y
		var past := along - from
		if past <= 0.0:
			return p
		var angle := past / radius
		var tight := radius * (1.0 - 0.06 * minf(angle, 6.0))
		var moved := from + sin(angle) * tight - along
		return p + Vector3(way.x * moved, tight * (1.0 - cos(angle)), way.y * moved))


static func _flat(rng: RandomNumberGenerator, creases: int) -> ArrayMesh:
	var piece := LitterMesh.new()
	piece.add_sheet(A4, 8, 11)
	_undulate(piece, rng, 0.006, 4.0)
	for i in creases:
		piece.fold(_crease(rng, 0.08, rng.randf_range(0.02, 0.06)))
	# A dog-eared corner that has sprung up.
	_roll(piece, Vector2(0.75, 0.66).normalized(), 0.115, 0.05)
	piece.settle()
	return piece.commit(0.8)


static func _curled(rng: RandomNumberGenerator, slant: float) -> ArrayMesh:
	var piece := LitterMesh.new()
	piece.add_sheet(A4, 12, 22)
	_roll(piece, Vector2.from_angle(PI * 0.5 - slant), rng.randf_range(-0.01, 0.03), rng.randf_range(0.04, 0.06))
	_roll(piece, Vector2.from_angle(-PI * 0.5 - slant * 0.4), rng.randf_range(0.05, 0.08), 0.09)
	piece.settle()
	return piece.commit(1.0)


## Crumpled, then opened out again.
static func _creased(rng: RandomNumberGenerator, creases: int, angle: float) -> ArrayMesh:
	var piece := LitterMesh.new()
	piece.add_sheet(A4, 2, 3)
	for i in creases:
		piece.fold(_crease(rng, 0.1, rng.randf_range(0.35, 1.0) * angle))
	piece.settle()
	return piece.commit(0.3)


## Crushed in a fist: planes close in on the sheet from every side.
static func _ball(rng: RandomNumberGenerator, radius: float) -> ArrayMesh:
	var piece := LitterMesh.new()
	piece.add_sheet(A4, 1, 1)
	for i in 5:
		piece.fold(_crease(rng, 0.09, rng.randf_range(0.3, 0.7)))
	var planes := 24
	for i in planes:
		var normal := LitterMesh.direction(rng)
		piece.fold(Plane(normal, lerpf(radius * 2.4, radius, float(i) / planes) * rng.randf_range(0.85, 1.1)))
	piece.settle()
	return piece.commit(0.2)


## Soaked through: it has let go and lies on the floor, with low soft wrinkles where it swelled.
static func _sodden(rng: RandomNumberGenerator, size: Vector2, color: Color) -> ArrayMesh:
	var piece := LitterMesh.new()
	piece.add_sheet(size, 18, 26, color)
	var noise := FastNoiseLite.new()
	noise.seed = rng.randi()
	noise.frequency = 5.5
	noise.fractal_octaves = 2
	piece.warp(func(p: Vector3) -> Vector3:
		var ridge := maxf(0.0, 1.0 - 7.0 * absf(noise.get_noise_2d(p.x + 0.4 * p.z, p.z * 0.6)))
		return p + Vector3(0.0, 0.0035 * ridge * ridge, 0.0))
	return piece.commit(1.0)


## A newspaper lying open: a few leaves on each other, not quite square, standing up a little at the middle fold.
static func _spread(rng: RandomNumberGenerator, turned_over: bool) -> ArrayMesh:
	var whole := LitterMesh.new()
	for leaf in 3:
		var piece := LitterMesh.new()
		piece.add_sheet(SPREAD, 14, 8, NEWS if leaf % 2 == 1 else NEWS_UNDER)
		var skew := rng.randf_range(-0.05, 0.05) * leaf
		var shift := Vector3(rng.randf_range(-0.012, 0.012), 0.0, rng.randf_range(-0.012, 0.012)) * leaf
		piece.warp(func(p: Vector3) -> Vector3:
			var hump := 0.012 * exp(-absf(p.x) / 0.05) + 0.006 * sin(p.x * 11.0 + p.z * 5.0) + 0.006
			var lift := 0.05 * pow(maxf(0.0, (p.x * 1.6 + p.z - 0.5) / 0.16), 2.0) if leaf == 2 else 0.0
			return Basis(Vector3.UP, skew) * (p + Vector3(0.0, hump + lift + 0.0016 * leaf, 0.0)) + shift)
		if turned_over and leaf == 2:  # the top leaf blown half over
			piece.fold(Plane(Vector3(0.985, 0.17, 0.05).normalized(), Vector3(0.09, 0.012, 0.0)))
		for index in piece.faces.size():
			whole.add(piece.faces[index], piece.uvs[index], piece.colors[index] if leaf < 2 else Color(LAYER_STEP, 0.5, 0.0))
	whole.settle()
	return whole.commit(0.7)


static func _news_crumpled(rng: RandomNumberGenerator) -> ArrayMesh:
	var piece := LitterMesh.new()
	piece.add_sheet(SPREAD, 2, 2, NEWS)
	piece.fold(Plane(Vector3(0.97, 0.24, 0.0).normalized(), Vector3(0.03, 0.0, 0.0)))
	for i in 16:
		piece.fold(_crease(rng, 0.15, rng.randf_range(0.2, 0.6)))
	piece.settle()
	return piece.commit(0.25)
