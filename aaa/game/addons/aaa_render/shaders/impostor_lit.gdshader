// Octahedral impostor with its own light: shade from the model's own depth, and the spread of the normals each pixel
// averages. For impostors baked by `aaa impostor`; the atlases are the same as impostor.gdshader's, so changing an
// older impostor's shader to this one needs no rebake. See impostor.gdshaderinc.
shader_type spatial;
render_mode cull_disabled, depth_draw_opaque;
// (Writes DEPTH and LIGHT_VERTEX from the stored surface depth, so it is not early-depth tested: fine for far props.)

#define IMPOSTOR_LIT
#include "impostor.gdshaderinc"
