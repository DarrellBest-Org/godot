// Octahedral impostor lit by the engine's own light: see impostor.gdshaderinc. Impostors baked before 2026-12-22 use
// it; `aaa impostor` now writes impostor_lit.gdshader.
shader_type spatial;
render_mode cull_disabled, depth_draw_opaque;
// (Writes DEPTH and LIGHT_VERTEX from the stored surface depth, so it is not early-depth tested: fine for far props.)

#include "impostor.gdshaderinc"
