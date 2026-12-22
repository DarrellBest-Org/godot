class_name AaaNightClock
extends RefCounted
## Where the moon and the stars stand for a place, a date and a time, and how much of the moon is lit. The moon follows
## the largest terms of the lunar theory (Meeus, Astronomical Algorithms, chapter 47), seen from the place and not from
## the Earth's centre, which moves it by up to a degree. Good to a few hundredths of a degree between 1900 and 2100.
## Directions use Godot's axes, north at -Z and east at +X; `days` counts from the J2000 epoch (see `days_since_2000`).

const EARTH_RADIUS_KM := 6378.14
const MOON_RADIUS_KM := 1737.4
## The mean distance that the moon's brightness is quoted for.
const MOON_MEAN_KM := 384400.0
## Terms of the moon's longitude (degrees) and distance (km): multiples of D, M, M', F, then both sizes.
const LONGITUDE: Array[Array] = [
	[0, 0, 1, 0, 6.288774, -20905.355], [2, 0, -1, 0, 1.274027, -3699.111], [2, 0, 0, 0, 0.658314, -2955.968],
	[0, 0, 2, 0, 0.213618, -569.925], [0, 1, 0, 0, -0.185116, 48.888], [0, 0, 0, 2, -0.114332, -3.149],
	[2, 0, -2, 0, 0.058793, 246.158], [2, -1, -1, 0, 0.057066, -152.138], [2, 0, 1, 0, 0.053322, -170.733],
	[2, -1, 0, 0, 0.045758, -204.586], [0, 1, -1, 0, -0.040923, -129.620], [1, 0, 0, 0, -0.034720, 108.743],
	[0, 1, 1, 0, -0.030383, 104.755], [2, 0, 0, -2, 0.015327, 10.321], [0, 0, 1, 2, -0.012528, 0.0],
	[0, 0, 1, -2, 0.010980, 79.661], [4, 0, -1, 0, 0.010675, -34.782], [0, 0, 3, 0, 0.010034, -23.210],
	[4, 0, -2, 0, 0.008548, -21.636], [2, 1, -1, 0, -0.007888, 24.208], [2, 1, 0, 0, -0.006766, 30.824],
	[1, 0, -1, 0, -0.005163, -8.379], [1, 1, 0, 0, 0.004987, -16.675], [2, -1, 1, 0, 0.004036, -12.831],
]
## The same for its latitude (degrees).
const LATITUDE: Array[Array] = [
	[0, 0, 0, 1, 5.128122], [0, 0, 1, 1, 0.280602], [0, 0, 1, -1, 0.277693], [2, 0, 0, -1, 0.173237],
	[2, 0, -1, 1, 0.055413], [2, 0, -1, -1, 0.046271], [2, 0, 0, 1, 0.032573], [0, 0, 2, 1, 0.017198],
	[2, 0, 1, -1, 0.009266], [0, 0, 2, -1, 0.008822], [2, -1, 0, -1, 0.008216], [2, 0, -2, -1, 0.004324],
	[2, 0, 1, 1, 0.004200],
]


## The moon as one place sees it.
class Moon:
	extends RefCounted
	## Toward the moon's centre.
	var direction := Vector3.UP
	var distance_km := MOON_MEAN_KM
	## Half the width of its disc, in radians.
	var radius := 0.0045
	## Turns directions into the moon's own axes: +Z its mean face toward the Earth, +Y its north, +X its east.
	var to_moon := Basis.IDENTITY


## Days from noon UTC on 1 January 2000. `utc_hours` may run past 24 or below 0.
static func days_since_2000(year: int, month: int, day: int, utc_hours: float) -> float:
	return AaaSunClock.julian_day(year, month, day) - 2451545.0 + utc_hours / 24.0


static func moon(latitude: float, longitude: float, days: float) -> Moon:
	var century := days / 36525.0
	var mean := 218.3164477 + 481267.88123421 * century - 0.0015786 * century * century
	var apart := deg_to_rad(297.8501921 + 445267.1114034 * century - 0.0018819 * century * century)
	var sun := deg_to_rad(357.5291092 + 35999.0502909 * century)
	var own := deg_to_rad(134.9633964 + 477198.8675055 * century + 0.0087414 * century * century)
	var node := deg_to_rad(93.2720950 + 483202.0175233 * century - 0.0036539 * century * century)
	var lon := mean
	var far := 385000.56
	for term: Array in LONGITUDE:
		var angle: float = term[0] * apart + term[1] * sun + term[2] * own + term[3] * node
		lon += term[4] * sin(angle)
		far += term[5] * cos(angle)
	var lat := 0.0
	for term: Array in LATITUDE:
		lat += term[4] * sin(term[0] * apart + term[1] * sun + term[2] * own + term[3] * node)
	var level := deg_to_rad(lat)
	var turn := deg_to_rad(lon)
	var sky := _ecliptic_to_local(latitude, longitude, days)
	var found := Moon.new()
	var centre := sky * Vector3(cos(level) * cos(turn), cos(level) * sin(turn), sin(level)) * far
	# From the Earth's centre to the place on its surface.
	centre.y -= EARTH_RADIUS_KM
	found.distance_km = centre.length()
	found.direction = centre / found.distance_km
	found.radius = MOON_RADIUS_KM / found.distance_km
	# It keeps its mean face to the Earth while it speeds up and slows down on its way, so we see a little round
	# its edges. Its axis leans 1.54 degrees from the ecliptic's, opposite to its orbit.
	var ascending := deg_to_rad(125.0445479 - 1934.1362891 * century)
	var lean := deg_to_rad(1.54)
	var north := Vector3(-sin(lean) * sin(ascending), sin(lean) * cos(ascending), cos(lean))
	var face := -Vector3(cos(deg_to_rad(mean)), sin(deg_to_rad(mean)), 0.0)
	face = (face - north * face.dot(north)).normalized()
	found.to_moon = Basis(sky * north.cross(face), sky * north, sky * face).orthonormalized().transposed()
	return found


## The share of the full moon's light left when the sun and the Earth stand `phase` radians apart as seen from the moon
## (0 full, PI new; Allen's formula). Half a moon gives only a tenth of the light.
static func phase_light(phase: float) -> float:
	var degrees := rad_to_deg(phase)
	return pow(10.0, -0.4 * (0.026 * degrees + 4.0e-9 * pow(degrees, 4.0)))


## Turns the star catalogue's directions (equator and equinox of 2000; X to the equinox, Z to the north pole) into
## Godot's axes.
static func stars_to_local(latitude: float, longitude: float, days: float) -> Basis:
	# The equinox drifts back along the ecliptic by 50.29 arc seconds a year.
	var drift := deg_to_rad(50.29 / 3600.0 * days / 365.25)
	var tilt := _tilt(days)
	return _ecliptic_to_local(latitude, longitude, days) * Basis(Vector3(0, 0, 1), drift) * Basis(Vector3(1, 0, 0), -tilt)


static func _tilt(days: float) -> float:
	return deg_to_rad(23.4392911 - 0.0130042 * days / 36525.0)


## From the ecliptic of the date (X to the equinox, Z to its north pole).
static func _ecliptic_to_local(latitude: float, longitude: float, days: float) -> Basis:
	var sidereal := deg_to_rad(fposmod(280.46061837 + 360.98564736629 * days + longitude, 360.0))
	var lat := deg_to_rad(latitude)
	var up := Vector3(cos(lat) * cos(sidereal), cos(lat) * sin(sidereal), sin(lat))
	var east := Vector3(-sin(sidereal), cos(sidereal), 0.0)
	var north := up.cross(east)
	var equator_to_local := Basis(east, up, -north).transposed()
	return equator_to_local * Basis(Vector3(1, 0, 0), _tilt(days))
