@tool
class_name AaaWeather
extends Resource
## What the sky and air are like in one kind of weather. Give one to `AaaSky.change_weather()`, which eases into it, or
## take a ready one with `AaaWeather.of()`. The game decides which weather it is; nothing here changes by itself.
##
## `rain`, `wetness`, `gusts` and `lightning` are for the game's own rain, materials, trees and sound: AaaSky eases them
## with the rest (`AaaSky.weather()`), so that they arrive with the clouds.

enum Kind { CLEAR, FAIR, BROKEN, OVERCAST, FOG, WIND, RAIN, STORM }

const PROPERTIES: Array[StringName] = [&"cloud_cover", &"cloud_base_km", &"cloud_thickness_km", &"cloud_density",
	&"cloud_height_variation", &"cirrus", &"visibility_km", &"haze_height_km", &"wind", &"rain", &"wetness", &"gusts",
	&"lightning", &"altocumulus", &"storminess"]
## What counts as all the way from one end to the other.
const SPANS: Dictionary[StringName, float] = {
	&"cloud_cover": 1.0, &"cloud_base_km": 2.0, &"cloud_thickness_km": 5.0, &"cloud_density": 100.0,
	&"cloud_height_variation": 1.0, &"cirrus": 1.0, &"haze_height_km": 2.0, &"rain": 1.0, &"wetness": 1.0, &"gusts": 1.0,
	&"lightning": 10.0, &"altocumulus": 1.0, &"storminess": 1.0,
}
const KINDS: Dictionary[Kind, Dictionary] = {
	Kind.CLEAR: {cloud_cover = 0.0, cirrus = 0.15},
	Kind.FAIR: {},
	Kind.BROKEN: {cloud_cover = 0.65, cloud_thickness_km = 1.4, altocumulus = 0.4, visibility_km = 45.0},
	Kind.OVERCAST: {cloud_cover = 1.0, cloud_base_km = 1.0, cloud_thickness_km = 1.0, cloud_height_variation = 0.5,
		cirrus = 0.0, visibility_km = 25.0},
	Kind.FOG: {cloud_cover = 1.0, cloud_base_km = 0.5, cloud_thickness_km = 0.5, cloud_height_variation = 0.5,
		cirrus = 0.0, visibility_km = 1.0, haze_height_km = 0.3, wind = Vector2(1.0, 0.3), gusts = 0.0, wetness = 0.15},
	Kind.WIND: {cloud_cover = 0.25, cloud_thickness_km = 0.8, cirrus = 0.5, altocumulus = 0.3, visibility_km = 40.0,
		wind = Vector2(15.0, 5.0), gusts = 0.8},
	Kind.RAIN: {cloud_cover = 1.0, cloud_base_km = 0.8, cloud_thickness_km = 1.8, cloud_density = 80.0,
		cloud_height_variation = 0.6, cirrus = 0.0, visibility_km = 11.0, wind = Vector2(8.0, 3.0), gusts = 0.4,
		storminess = 0.4, rain = 0.35, wetness = 1.0},
	Kind.STORM: {cloud_cover = 0.97, cloud_base_km = 1.0, cloud_thickness_km = 5.0, cloud_density = 110.0,
		cloud_height_variation = 0.9, cirrus = 0.0, altocumulus = 0.9, visibility_km = 25.0,
		wind = Vector2(17.0, 6.0), gusts = 1.0, storminess = 1.0, rain = 1.0, wetness = 1.0, lightning = 4.0},
}

@export_group("Clouds")
@export_range(0.0, 1.0, 0.01) var cloud_cover := 0.35
@export_range(0.2, 6.0, 0.05) var cloud_base_km := 1.3
@export_range(0.1, 6.0, 0.05) var cloud_thickness_km := 1.2
@export_range(1.0, 120.0, 1.0) var cloud_density := 90.0
@export_range(0.0, 1.0, 0.01) var cloud_height_variation := 0.8
@export_range(0.0, 1.0, 0.01) var cirrus := 0.25
@export_range(0.0, 1.0, 0.01) var altocumulus := 0.0
## Towers and dark, ragged bases with thin cloud between them.
@export_range(0.0, 1.0, 0.01) var storminess := 0.0

@export_group("Air")
@export_range(0.5, 300.0, 0.5) var visibility_km := 60.0
@export_range(0.05, 4.0, 0.05) var haze_height_km := 1.2
## Metres per second, toward (east, south).
@export var wind := Vector2(6.0, 2.0)

@export_group("For the game")
## Millimetres an hour over 25: 0 dry, 0.2 a drizzle, 1 a downpour. AaaSky draws it as far shafts under the clouds.
@export_range(0.0, 1.0, 0.01) var rain := 0.0
## How wet open ground is once the weather has lasted.
@export_range(0.0, 1.0, 0.01) var wetness := 0.0
## How much the wind comes in gusts.
@export_range(0.0, 1.0, 0.01) var gusts := 0.2
## Flashes a minute.
@export_range(0.0, 30.0, 0.1) var lightning := 0.0


## A weather to start from. Change a copy of it as you like.
static func of(kind: Kind) -> AaaWeather:
	var made := AaaWeather.new()
	for property: String in KINDS[kind]:
		made.set(property, KINDS[kind][property])
	return made


## A copy of this one, moved `share` (0 to 1) of the way toward `other`.
func toward(other: AaaWeather, share: float) -> AaaWeather:
	var made := AaaWeather.new()
	for property in PROPERTIES:
		made.set(property, lerp(get(property), other.get(property), share))
	# Air clears and thickens by factors: from 60 to 1 km, the middle is 8.
	made.visibility_km = visibility_km * pow(other.visibility_km / visibility_km, share)
	return made


## How far apart two weathers are, 0 to about 1, by the property that differs most.
func distance_to(other: AaaWeather) -> float:
	var most := absf(log(other.visibility_km / visibility_km)) / 5.0
	for property: StringName in SPANS:
		most = maxf(most, absf(other.get(property) - get(property)) / SPANS[property])
	return maxf(most, wind.distance_to(other.wind) / 30.0)
