// A pane of glass: refraction, absorption, frosting, dispersion, reflection and dirt. See glass_surface.gdshaderinc.
// Fog is off on the pane: what it shows is already fogged, and Godot would add the fog in front of it twice.
shader_type spatial;
render_mode blend_premul_alpha, depth_draw_never, cull_disabled, fog_disabled;

#include "glass_pane.gdshaderinc"
