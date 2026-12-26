class_name AaaShadowTuning
extends RefCounted
## Shadow-map settings that bring a sun's shadow closer to what casts it, measured on the contact test scene
## (slices/contact) against a 16384 shadow map fitted to the view. For a scene to call on its own light:
##
##     AaaShadowTuning.tighten(sun)
##
## docs/COMMANDS.md, "Contact shadows", has the numbers and what did not help.

## Most of the gap under a thin lip comes from the normal bias, which moves the lookup by whole texels; a little more
## depth bias keeps the floor clean without it.
const NORMAL_BIAS := 0.6
const BIAS := 0.06
## Godot widens its filter by this; `light_angular_distance` still softens the shadow with distance.
const BLUR := 0.6


## Sets `sun`'s bias and blur, and nothing else (its splits, reach and angular size stay as authored).
static func tighten(sun: DirectionalLight3D) -> void:
	sun.shadow_normal_bias = NORMAL_BIAS
	sun.shadow_bias = BIAS
	sun.shadow_blur = BLUR
