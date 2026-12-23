shader_type spatial;
// Cut-out peeled bark shell on standing dead snags (bark.gdshaderinc): tiled repeat_enable with crisp alpha-scissor
// and bidirectional LOD dissolve.
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, specular_schlick_ggx;

#define BARK_CUTOUT
#include "bark.gdshaderinc"
