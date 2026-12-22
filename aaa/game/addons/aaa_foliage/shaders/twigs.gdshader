shader_type spatial;
// Bark on cut-out cards (bark.gdshaderinc), with the importer's depth pre-pass for soft edges.
render_mode cull_disabled, depth_draw_opaque, depth_prepass_alpha, diffuse_burley, specular_schlick_ggx;

#define BARK_ALPHA
#include "bark.gdshaderinc"
