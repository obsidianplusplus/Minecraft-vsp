#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut shell_v(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv  = float2(p.x, p.y);          // v not flipped: the source is bottom-up
    return o;
}
fragment float4 shell_f(VOut in [[stage_in]],
                        texture2d<float> src [[texture(0)]],
                        sampler smp [[sampler(0)]]) {
    return float4(src.sample(smp, in.uv).rgb, 1.0);
}
