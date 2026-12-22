class_name AaaSunClock
extends RefCounted
## Where the sun stands for a place, a date and a time (NOAA's solar calculator equations, good to about 0.01 degrees
## between 1900 and 2100).


## Direction to the sun in Godot's axes with north at -Z and east at +X. `utc_hours` counts from midnight UTC of the
## date and may run past 24 or below 0.
static func direction(latitude: float, longitude: float, year: int, month: int, day: int, utc_hours: float) -> Vector3:
	var century := (julian_day(year, month, day) + utc_hours / 24.0 - 2451545.0) / 36525.0
	var mean_longitude := fposmod(280.46646 + century * (36000.76983 + century * 0.0003032), 360.0)
	var anomaly := deg_to_rad(357.52911 + century * (35999.05029 - 0.0001537 * century))
	var centre := (sin(anomaly) * (1.914602 - century * (0.004817 + 0.000014 * century))
		+ sin(2.0 * anomaly) * (0.019993 - 0.000101 * century) + sin(3.0 * anomaly) * 0.000289)
	var node := deg_to_rad(125.04 - 1934.136 * century)
	var apparent := deg_to_rad(mean_longitude + centre - 0.00569 - 0.00478 * sin(node))
	var tilt := deg_to_rad(23.0 + (26.0 + (21.448 - century * (46.815 + century * (0.00059 - century * 0.001813)))
		/ 60.0) / 60.0 + 0.00256 * cos(node))
	var declination := asin(sin(tilt) * sin(apparent))
	var right_ascension := rad_to_deg(atan2(cos(tilt) * sin(apparent), cos(apparent)))
	# Degrees the mean sun is ahead of the real one.
	var ahead := wrapf(mean_longitude - 0.0057183 - right_ascension, -180.0, 180.0)
	var hour_angle := deg_to_rad(utc_hours * 15.0 + longitude + ahead - 180.0)
	var lat := deg_to_rad(latitude)
	var east := -cos(declination) * sin(hour_angle)
	var north := sin(declination) * cos(lat) - cos(declination) * cos(hour_angle) * sin(lat)
	var up := sin(declination) * sin(lat) + cos(declination) * cos(hour_angle) * cos(lat)
	return Vector3(east, up, -north).normalized()


## The Julian day at midnight UTC.
static func julian_day(year: int, month: int, day: int) -> float:
	if month <= 2:
		year -= 1
		month += 12
	var century := floori(year / 100.0)
	return floorf(365.25 * (year + 4716)) + floorf(30.6001 * (month + 1)) + day + 2 - century + floorf(century / 4.0) - 1524.5


## Direction from elevation above the horizon and compass bearing (0 north, 90 east), in degrees.
static func from_angles(elevation: float, bearing: float) -> Vector3:
	var up := deg_to_rad(elevation)
	var turn := deg_to_rad(bearing)
	return Vector3(cos(up) * sin(turn), sin(up), -cos(up) * cos(turn))
