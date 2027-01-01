shader_type spatial;
render_mode unshaded, depth_draw_opaque, cull_back;
varying float h;
void vertex(){h=VERTEX.y;}
void fragment(){
    float v = clamp(h / 150.0, 0.0, 1.0);
    float stripe = smoothstep(0.05, 0.15, abs(fract(h / 5.0) - 0.5));
    ALBEDO = mix(vec3(0.14, 0.24, 0.12), vec3(0.64, 0.53, 0.32), v) * mix(0.72,1.0,stripe);
}
