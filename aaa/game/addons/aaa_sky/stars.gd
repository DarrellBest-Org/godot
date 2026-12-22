class_name AaaStars
extends RefCounted
## The 9,096 stars the eye can see (Yale Bright Star Catalogue, 5th edition), laid out so that a sky shader finds the
## ones near a direction with one read: the sphere is cut into cells, and each cell lists the stars in and just round it.

const CATALOGUE := "res://addons/aaa_sky/data/stars.res"
## How bright the unresolved stars are by right ascension and declination: the square root of a share of MILKY_WAY_MOST.
const MILKY_WAY := "res://addons/aaa_sky/data/milky_way.res"
const MILKY_WAY_MOST := 9e-4 # cd/m2
const MOON_MAP := "res://addons/aaa_sky/data/moon.res"
const CELLS := 128
## A star is drawn no wider than this (radians), so it must be listed in every cell that close.
const REACH := 0.0045
const LIST_WIDTH := 256

## First star and number of stars of each cell of an octahedral map.
var cells: ImageTexture
## Two texels a star: its direction, then its light (linear sRGB, in lux).
var list: ImageTexture
## The moon's near side and far side by longitude and latitude (NASA's LROC mosaic); 0.5 is its average.
var moon: ImageTexture
var milky_way: ImageTexture


func _init(white_kelvin: float) -> void:
	var map := (load(MOON_MAP) as Image).duplicate() as Image
	map.generate_mipmaps()
	moon = ImageTexture.create_from_image(map)
	milky_way = ImageTexture.create_from_image(load(MILKY_WAY) as Image)
	# One texel a star: right ascension, declination (degrees, 2000), visual magnitude, B-V colour; brightest first.
	var catalogue: PackedFloat32Array = (load(CATALOGUE) as Image).get_data().to_float32_array()
	var white := AaaSkyAir.daylight(white_kelvin)
	var directions := PackedVector3Array()
	var lights := PackedVector3Array()
	var members: Array[PackedInt32Array] = []
	members.resize(CELLS * CELLS)
	for i in range(0, catalogue.size(), 4):
		if catalogue[i + 2] > 20.0:
			break
		var level := deg_to_rad(catalogue[i + 1])
		var turn := deg_to_rad(catalogue[i])
		var toward := Vector3(cos(level) * cos(turn), cos(level) * sin(turn), sin(level))
		var side := toward.cross(Vector3.UP if absf(toward.y) < 0.9 else Vector3.RIGHT).normalized() * REACH
		var other := toward.cross(side)
		var home := {}
		for near: Vector3 in [toward, toward + side, toward - side, toward + other, toward - other,
				toward + (side + other) * 0.71, toward + (side - other) * 0.71, toward - (side + other) * 0.71,
				toward - (side - other) * 0.71]:
			home[_cell(near)] = true
		for cell: int in home:
			members[cell].append(directions.size())
		directions.append(toward)
		lights.append(colour(catalogue[i + 3]) / white * light(catalogue[i + 2]))
	var index := PackedFloat32Array()
	var stars := PackedFloat32Array()
	var count := 0
	for cell in members:
		index.append_array([count, cell.size()])
		for star in cell:
			var d := directions[star]
			var l := lights[star]
			stars.append_array([d.x, d.y, d.z, 0.0, l.x, l.y, l.z, 0.0])
		count += cell.size()
	var rows := ceili(count * 2 / float(LIST_WIDTH))
	stars.resize(rows * LIST_WIDTH * 4)
	cells = ImageTexture.create_from_image(Image.create_from_data(CELLS, CELLS, false, Image.FORMAT_RGF,
		index.to_byte_array()))
	list = ImageTexture.create_from_image(Image.create_from_data(LIST_WIDTH, rows, false, Image.FORMAT_RGBAF,
		stars.to_byte_array()))


## Lux of a star as photographs show it. Magnitude 0 is really 2.54 millionths of a lux, but lenses smear a star out and
## the bright ones clip: measured against the sky beside them, a tenth is left at magnitude 0, a half at 6.
static func light(magnitude: float) -> float:
	return 2.54e-6 * pow(10.0, -0.4 * magnitude) * minf(0.11 * pow(10.0, 0.1 * magnitude), 1.0)


static func _cell(toward: Vector3) -> int:
	var at := toward.octahedron_encode() * CELLS
	return mini(int(at.y), CELLS - 1) * CELLS + mini(int(at.x), CELLS - 1)


## Linear sRGB of luminance 1 for a star of this B-V colour index.
static func colour(b_v: float) -> Vector3:
	var kelvin := 4600.0 * (1.0 / (0.92 * b_v + 1.7) + 1.0 / (0.92 * b_v + 0.62))
	return black_body(clampf(kelvin, 1700.0, 25000.0))


## Linear sRGB of luminance 1 of a glowing body (Kim's fit to the Planckian locus, 1667 to 25000 K).
static func black_body(kelvin: float) -> Vector3:
	var t := 1000.0 / kelvin
	var x := (-0.2661239 * t * t * t - 0.2343589 * t * t + 0.8776956 * t + 0.179910 if kelvin < 4000.0
		else -3.0258469 * t * t * t + 2.1070379 * t * t + 0.2226347 * t + 0.240390)
	var y := -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
	if kelvin >= 4000.0:
		y = 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483
	elif kelvin >= 2222.0:
		y = -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
	var xyz := Vector3(x / y, 1.0, (1.0 - x - y) / y)
	var rgb := Vector3(xyz.dot(Vector3(3.2406, -1.5372, -0.4986)), xyz.dot(Vector3(-0.9689, 1.8758, 0.0415)),
		xyz.dot(Vector3(0.0557, -0.2040, 1.0570))).max(Vector3.ZERO)
	return rgb / rgb.dot(AaaSkyAir.LUMINANCE)
