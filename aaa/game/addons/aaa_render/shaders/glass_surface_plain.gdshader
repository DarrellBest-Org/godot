// glass_surface.gdshader for when screen reads are off (AaaGlass.set_screen_reads): the same dirt, reflection and
// opacity over plain sorted alpha, with no refraction, blur or dispersion and only a hint of the glass's colour.
shader_type spatial;
render_mode blend_premul_alpha, depth_draw_never, cull_disabled, fog_disabled;

#define GLASS_NO_SCREEN
#include "glass_pane.gdshaderinc"
