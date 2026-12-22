extends SceneTree
## What AaaNightClock says for the times and places in a JSON file, for tests/test_sky_night.py:
## {"planets": [[latitude, longitude, days since 2000]], "shadows": [days since 2000]}.


func _initialize() -> void:
	var asked: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(OS.get_cmdline_user_args()[0]))
	var planets := []
	for at: Array in asked.planets:
		var found := AaaNightClock.planets(at[0], at[1], at[2])
		var row := {}
		for planet in found:
			var toward := found[planet].direction
			row[planet] = [toward.x, toward.y, toward.z, found[planet].magnitude]
		planets.append(row)
	var shadows := []
	for days: float in asked.shadows:
		var moon := AaaNightClock.moon(0.0, 0.0, days)
		var light := moon.sunlight()
		shadows.append([moon.shadow.length(), moon.umbra, moon.penumbra, light.x, light.y, light.z, light.w])
	print("NIGHT " + JSON.stringify({"planets": planets, "shadows": shadows}))
	quit(0)
