class_name AaaSkyAir
extends RefCounted
## The physics behind AaaSky on the CPU side: what the air is made of at the four wavelengths the shaders carry, the
## sun's colour through it, and the matrix from those wavelengths to linear sRGB. aaa/src/aaa_platform/sky_spectral.py
## is the same air at 37 wavelengths; its fit_matrix() made MATRIX, and tests/test_sky.py compares the two.
## A set of four wavelengths travels in a Vector4, 440 nm in x to 650 nm in w. Heights are kilometres.

const WAVELENGTHS := Vector4(0.44, 0.52, 0.58, 0.65)  # micrometres
const SOLAR := Vector4(1.91198, 1.8685, 1.8147, 1.52143)  # W/m2/nm above the air, ASTM G-173
const OZONE := Vector4(8.502e-05, 0.001149, 0.002363, 0.001203)  # absorption per km at the ozone layer's middle, per 300 Dobson units
## Rows to linear sRGB; the sun above the air has luminance 1.
const MATRIX: Array[Vector4] = [
	Vector4(0.039318, -0.363243, 0.690270, 0.290623),
	Vector4(-0.028906, 0.336733, 0.256876, -0.041767),
	Vector4(0.437541, 0.186107, -0.137601, 0.013454),
]
const LUMINANCE := Vector3(0.2126, 0.7152, 0.0722)
const GROUND := 6360.0
const AIR := 100.0
const RAYLEIGH_HEIGHT := 8.0
## Koschmieder: contrast falls to 2 percent at the visual range.
const VISUAL_RANGE := 3.912
## Kilometres of visibility where haze begins to be mist, and where it is nothing else.
const MIST_FROM := 15.0
const MIST_FULL := 3.0

var rayleigh: Vector4
var aerosol: Vector4
var aerosol_loss: Vector4
var ozone: Vector4
var aerosol_height: float
var rows: Array[Vector4]


func _init(visibility_km: float, aerosol_height_km: float, ozone_dobson: float, white_kelvin: float,
		energy: float) -> void:
	aerosol_height = maxf(aerosol_height_km, 0.05)
	var green := 1.24062e-3 * pow(0.55, -4.0)
	var haze := maxf(VISUAL_RANGE / maxf(visibility_km, 0.1) - green, 0.0)
	# Dry haze takes the blue first and swallows a little; when it is thick enough to hide the next hills it is water,
	# which does neither, so mist is white and not brown.
	var mist := clampf(log(MIST_FROM / maxf(visibility_km, 0.1)) / log(MIST_FROM / MIST_FULL), 0.0, 1.0)
	for i in 4:
		rayleigh[i] = 1.24062e-3 * pow(WAVELENGTHS[i], -4.0)
		aerosol_loss[i] = haze * pow(WAVELENGTHS[i] / 0.55, -1.2 * (1.0 - mist))
	aerosol = aerosol_loss * lerpf(0.94, 0.999, mist)
	ozone = OZONE * (ozone_dobson / 300.0)
	# A white surface shows its irradiance / PI, and Godot draws one lit by energy 1 at 1.0: radiance times PI.
	var white := daylight(white_kelvin)
	for channel in 3:
		rows.append(MATRIX[channel] * (PI * energy / white[channel]))


## Linear sRGB of daylight at a colour temperature (CIE D series), luminance 1.
static func daylight(kelvin: float) -> Vector3:
	var t := clampf(kelvin, 4000.0, 25000.0)
	var x := 0.244063 + 0.09911e3 / t + 2.9678e6 / (t * t) - 4.6070e9 / (t * t * t)
	if t > 7000.0:
		x = 0.237040 + 0.24748e3 / t + 1.9018e6 / (t * t) - 2.0064e9 / (t * t * t)
	var y := -3.0 * x * x + 2.870 * x - 0.275
	var xyz := Vector3(x / y, 1.0, (1.0 - x - y) / y)
	return Vector3(xyz.dot(Vector3(3.2406, -1.5372, -0.4986)), xyz.dot(Vector3(-0.9689, 1.8758, 0.0415)),
		xyz.dot(Vector3(0.0557, -0.2040, 1.0570)))


func to_rgb(light: Vector4) -> Vector3:
	return Vector3(light.dot(rows[0]), light.dot(rows[1]), light.dot(rows[2]))


## Share of the sun left at `height` when it stands at elevation asin(`mu`), at the four wavelengths. The disc
## sets over its own width.
func transmittance(height: float, mu: float) -> Vector4:
	var r := GROUND + height
	var b := r * mu
	var gap := (AIR - height) * (2.0 * GROUND + AIR + height)
	var end := sqrt(maxf(b * b + gap, 0.0)) - b
	var depth := Vector4.ZERO
	const STEPS := 64
	for i in STEPS:
		var from := pow(i / float(STEPS), 2.0)
		var to := pow((i + 1) / float(STEPS), 2.0)
		var t := end * 0.5 * (from + to)
		var here := maxf(sqrt(r * r + t * t + 2.0 * r * t * mu) - GROUND, 0.0)
		var layer := maxf((here - 10.0) / 15.0 if here < 25.0 else (40.0 - here) / 15.0, 0.0)
		depth += (rayleigh * exp(-here / RAYLEIGH_HEIGHT) + aerosol_loss * exp(-here / aerosol_height)
			+ ozone * layer) * (end * (to - from))
	var horizon := -sqrt(maxf(1.0 - pow(GROUND / r, 2.0), 0.0))
	var up := clampf((mu - horizon) / 0.0047 * 0.5 + 0.5, 0.0, 1.0)
	return Vector4(exp(-depth.x), exp(-depth.y), exp(-depth.z), exp(-depth.w)) * up


## The sun's light on a surface facing it, in Godot light units (linear sRGB; energy times colour).
func sunlight(height: float, mu: float) -> Vector3:
	return light_through(SOLAR, height, mu)


## The same for any far lamp that sends `above` to the top of the air.
func light_through(above: Vector4, height: float, mu: float) -> Vector3:
	var rgb := to_rgb(transmittance(height, mu) * above) / PI
	return rgb.max(Vector3.ZERO)
