class_name AaaNightClock
extends RefCounted
## Where the moon, the planets and the stars stand for a place, a date and a time. The moon follows
## the largest terms of the lunar theory (Meeus, Astronomical Algorithms, chapter 47), seen from the place and not from
## the Earth's centre, which moves it by up to a degree. Good to a few hundredths of a degree between 1900 and 2100.
## Directions use Godot's axes, north at -Z and east at +X; `days` counts from the J2000 epoch (see `days_since_2000`).

const EARTH_RADIUS_KM := 6378.14
const MOON_RADIUS_KM := 1737.4
## The mean distance that the moon's brightness is quoted for.
const MOON_MEAN_KM := 384400.0
## Days that our clocks lag behind the even time the moon and planets keep: 69 s today, 29 s in 1950.
const CLOCK_LAG := 69.0 / 86400.0
const RADIANS_PER_SECOND_OF_ARC := PI / 648000.0
## The share of sunlight that the Earth's air bends into its shadow, at the sky's four wavelengths, where the shadow
## begins, and how fast it falls toward the middle (e-folds over the shadow's radius). The blue is lost on its way
## through so much air. A moon deep inside is some ten thousand times fainter than a full one.
const SHADOW_LIGHT := Vector4(2.0e-4, 2.6e-4, 4.0e-4, 9.0e-4)
const SHADOW_FALL := Vector4(7.0, 5.5, 4.2, 2.6)
## Orbits in the ecliptic of 2000 (JPL, "Approximate Positions of the Planets", 1800 to 2050): half the long axis (AU),
## eccentricity, tilt, mean longitude, longitudes of the perihelion and the ascending node (degrees), then what each
## gains in a century.
const EARTH_ORBIT: Array[float] = [1.00000261, 0.01671123, -0.00001531, 100.46457166, 102.93768193, 0.0,
	0.00000562, -0.00004392, -0.01294668, 35999.37244981, 0.32327364, 0.0]
const ORBITS: Dictionary[StringName, Array] = {
	&"mercury": [0.38709927, 0.20563593, 7.00497902, 252.25032350, 77.45779628, 48.33076593,
		0.00000037, 0.00001906, -0.00594749, 149472.67411175, 0.16047689, -0.12534081],
	&"venus": [0.72333566, 0.00677672, 3.39467605, 181.97909950, 131.60246718, 76.67984255,
		0.00000390, -0.00004107, -0.00078890, 58517.81538729, 0.00268329, -0.27769418],
	&"mars": [1.52371034, 0.09339410, 1.84969142, -4.55343205, -23.94362959, 49.55953891,
		0.00001847, 0.00007882, -0.00813131, 19140.30268499, 0.44441088, -0.29257343],
	&"jupiter": [5.20288700, 0.04838624, 1.30439695, 34.39644051, 14.72847983, 100.47390909,
		-0.00011607, -0.00013253, -0.00183714, 3034.74612775, 0.21252668, 0.20469106],
	&"saturn": [9.53667594, 0.05386179, 2.48599187, 49.95424423, 92.59887831, 113.66242448,
		-0.00125060, -0.00050991, 0.00193609, 1222.49362201, -0.41897216, -0.28867794],
}
## The pull of Jupiter and Saturn on each other: multiples of their mean longitudes, then the cosine's and sine's share
## (degrees of longitude; fitted to VSOP87 from 1950 to 2080).
const PULLS: Dictionary[StringName, Array] = {
	&"jupiter": [[0, 0, -0.0110, 0.0], [2, -2, 0.0005, 0.0578], [1, -2, -0.0111, 0.0448]],
	&"saturn": [[0, 0, 0.1502, 0.0], [1, -2, 0.0353, -0.1116], [2, -5, 0.1288, 0.2064], [2, -4, 0.0269, -0.0362]],
}
## Toward the north pole of Saturn, which its rings go round (ecliptic of 2000).
const SATURN_POLE := Vector3(0.08547, 0.46242, 0.88254)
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
	## The Earth's shadow where the moon is, in radii of the moon: from the moon's centre to the shadow's, and how far
	## from there the sun is hidden whole and in part.
	var shadow := Vector3.ZERO
	var umbra := 0.0
	var penumbra := 0.0

	func in_shadow() -> bool:
		return umbra > 0.0 and shadow.length() < penumbra + 1.0

	## The share of the sun's light that reaches its near side, at the sky's four wavelengths.
	func sunlight() -> Vector4:
		if not in_shadow():
			return Vector4.ONE
		var sum := Vector4.ZERO
		const RINGS := 6
		const SPOKES := 12
		for ring in RINGS:
			for spoke in SPOKES:
				# Rings of the same area.
				var off := Vector2.from_angle(TAU * spoke / SPOKES) * sqrt((ring + 0.5) / RINGS)
				var away := (off - Vector2(shadow.length(), 0.0)).length()
				var share := smoothstep(umbra, penumbra, away)
				var deep := maxf(1.0 - away / umbra, 0.0)
				for i in 4:
					sum[i] += share + (1.0 - share) * SHADOW_LIGHT[i] * exp(-SHADOW_FALL[i] * deep)
		return sum / (RINGS * SPOKES)


## A planet as one place sees it.
class Planet:
	extends RefCounted
	var direction := Vector3.UP
	## Its visual magnitude outside the air.
	var magnitude := 0.0


## Days from noon UTC on 1 January 2000. `utc_hours` may run past 24 or below 0.
static func days_since_2000(year: int, month: int, day: int, utc_hours: float) -> float:
	return AaaSunClock.julian_day(year, month, day) - 2451545.0 + utc_hours / 24.0


static func moon(latitude: float, longitude: float, days: float) -> Moon:
	var century := (days + CLOCK_LAG) / 36525.0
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
	var centre := Vector3(cos(level) * cos(turn), cos(level) * sin(turn), sin(level)) * far
	_find_shadow(found, centre, century, sky)
	centre = sky * centre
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


## The Earth's shadow beside a moon at `centre` (km from the Earth's, ecliptic of the date).
static func _find_shadow(found: Moon, centre: Vector3, century: float, sky: Basis) -> void:
	var anomaly := deg_to_rad(357.5291092 + 35999.0502909 * century)
	var turn := deg_to_rad(280.46646 + 36000.76983 * century + 1.914602 * sin(anomaly)
		+ 0.019993 * sin(2.0 * anomaly) - 0.00569)
	var away := -Vector3(cos(turn), sin(turn), 0.0)  # from the sun
	var along := centre.dot(away)
	if along <= 0.0:
		return
	var sun_radius := 959.63 / (1.000140 - 0.016708 * cos(anomaly) - 0.000139 * cos(2.0 * anomaly))
	# The air makes the Earth's shadow a hundredth wider than its ground (Danjon).
	var earth := EARTH_RADIUS_KM * 1.01
	found.shadow = sky * (away * along - centre) / MOON_RADIUS_KM
	found.umbra = (earth + along * (8.794 - sun_radius) * RADIANS_PER_SECOND_OF_ARC) / MOON_RADIUS_KM
	found.penumbra = (earth + along * (8.794 + sun_radius) * RADIANS_PER_SECOND_OF_ARC) / MOON_RADIUS_KM


## The five planets the eye can see, by name.
static func planets(latitude: float, longitude: float, days: float) -> Dictionary[StringName, Planet]:
	var century := (days + CLOCK_LAG) / 36525.0
	var earth := _on_orbit(EARTH_ORBIT, century, 0.0)
	var to_local := _ecliptic_to_local(latitude, longitude, days) * _drift(days)
	var found: Dictionary[StringName, Planet] = {}
	for planet in ORBITS:
		var pull := 0.0
		for term: Array in PULLS.get(planet, []):
			var angle := deg_to_rad(term[0] * (34.396 + 3034.7461 * century) + term[1] * (49.954 + 1222.4936 * century))
			pull += term[2] * cos(angle) + term[3] * sin(angle)
		var from_sun := _on_orbit(ORBITS[planet], century, pull)
		var seen := from_sun - earth
		var one := Planet.new()
		one.direction = (to_local * seen).normalized()
		one.magnitude = 5.0 * log(from_sun.length() * seen.length()) / log(10.0) + _own_magnitude(planet, from_sun, seen)
		found[planet] = one
	return found


## In AU from the sun, in the ecliptic of 2000.
static func _on_orbit(orbit: Array, century: float, pull: float) -> Vector3:
	var now: Array[float] = []
	for i in 6:
		now.append(orbit[i] + orbit[i + 6] * century)
	var mean := deg_to_rad(fposmod(now[3] - now[4], 360.0))
	var round_ellipse := mean
	for i in 5:
		round_ellipse -= ((round_ellipse - now[1] * sin(round_ellipse) - mean) / (1.0 - now[1] * cos(round_ellipse)))
	var flat := Vector3(now[0] * (cos(round_ellipse) - now[1]),
		now[0] * sqrt(1.0 - now[1] * now[1]) * sin(round_ellipse), 0.0)
	return (Basis(Vector3(0, 0, 1), deg_to_rad(now[5] + pull)) * Basis(Vector3(1, 0, 0), deg_to_rad(now[2]))
		* Basis(Vector3(0, 0, 1), deg_to_rad(now[4] - now[5])) * flat)


## The magnitude at 1 AU from sun and Earth, by how much of its lit side shows (Mallama and Hilton 2018, as in the
## Astronomical Almanac).
static func _own_magnitude(planet: StringName, from_sun: Vector3, seen: Vector3) -> float:
	var a := rad_to_deg(from_sun.angle_to(seen))
	match planet:
		&"mercury":
			return -0.613 + a * (0.06328 + a * (-1.6336e-3 + a * (3.3644e-5 + a * (-3.4265e-7
				+ a * (1.6893e-9 - a * 3.0334e-12)))))
		&"venus":
			if a > 163.7:
				return 236.05828 + a * (-2.81914 + a * 8.39034e-3)
			return -4.384 + a * (-1.044e-3 + a * (3.687e-4 + a * (-2.814e-6 + a * 8.938e-9)))
		&"mars":
			return -1.601 + a * (0.02267 - a * 1.302e-4)
		&"jupiter":
			return -9.395 + a * (-3.7e-4 + a * 6.16e-4)
	# Saturn's rings give more light than its ball when they are open.
	var open := absf(seen.normalized().dot(SATURN_POLE))
	return -8.914 + 0.026 * a - open * (1.825 + 0.378 * exp(-2.25 * a))


## The share of the full moon's light left when the sun and the Earth stand `phase` radians apart as seen from the moon
## (0 full, PI new; Allen's formula). Half a moon gives only a tenth of the light.
static func phase_light(phase: float) -> float:
	var degrees := rad_to_deg(phase)
	return pow(10.0, -0.4 * (0.026 * degrees + 4.0e-9 * pow(degrees, 4.0)))


## Turns the star catalogue's directions (equator and equinox of 2000; X to the equinox, Z to the north pole) into
## Godot's axes.
static func stars_to_local(latitude: float, longitude: float, days: float) -> Basis:
	return _ecliptic_to_local(latitude, longitude, days) * _drift(days) * Basis(Vector3(1, 0, 0), -_tilt(days))


## From the ecliptic of 2000 to that of the date: the equinox drifts back along it by 50.29 arc seconds a year.
static func _drift(days: float) -> Basis:
	return Basis(Vector3(0, 0, 1), deg_to_rad(50.29 / 3600.0 * days / 365.25))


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
