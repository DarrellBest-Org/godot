shader_type spatial;
render_mode diffuse_burley, specular_schlick_ggx;
// Teeth, gums and the inside of the mouth: wet, and moved by the face rig.

#include "res://addons/aaa_character/shaders/rig.gdshaderinc"

uniform vec4 colour : source_color = vec4(0.35, 0.1, 0.08, 1.0);
uniform float roughness : hint_range(0.0, 1.0) = 0.3;
/// How far forward the teeth reach (m, along the head's +Z), and how deep behind that the light falls to a third.
/// Engine shadows are too coarse for a mouth and sky light has none, so without this it glows.
uniform float front = 0.1;
uniform float falloff = 0.012;

varying float light_in;

void vertex() {
	light_in = 0.55 * exp(-max(front - VERTEX.z, 0.0) / falloff);
	rig_mesh(UV2.x, UV2.y, CUSTOM0.x, VERTEX, NORMAL);
}

void fragment() {
	ALBEDO = colour.rgb * light_in;
	SPECULAR = 0.5 * light_in;
	ROUGHNESS = roughness;
}
