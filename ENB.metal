#include <metal_stdlib>
using namespace metal;

struct P {
    float sharp, expo, shoulder, lift, contrast, sat, vib, temp;
    float bloom, rays, sunX, flare, streak, vignette, box, dehaze, hasFx, hasLut;
};
struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut enbVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    VOut o;
    o.pos = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
    o.uv = uv;
    return o;
}

constexpr sampler smp(filter::linear, address::clamp_to_edge);
constant float3 LUMA = float3(0.2126, 0.7152, 0.0722);

fragment float4 enbBright(VOut in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float3 c = pow(saturate(src.sample(smp, in.uv).rgb), float3(2.2));
    return float4(c * smoothstep(0.7, 1.0, dot(c, LUMA)), 1);
}

fragment float4 enbBlur(VOut in [[stage_in]], texture2d<float> src [[texture(0)]],
                        constant float2 &dir [[buffer(0)]]) {
    float2 s = dir / float2(src.get_width(), src.get_height());
    float3 c = src.sample(smp, in.uv).rgb * 0.227;
    c += (src.sample(smp, in.uv + s * 1.385).rgb + src.sample(smp, in.uv - s * 1.385).rgb) * 0.316;
    c += (src.sample(smp, in.uv + s * 3.231).rgb + src.sample(smp, in.uv - s * 3.231).rgb) * 0.070;
    return float4(c, 1);
}

// Chạy ở 1/4 độ phân giải nên nhẹ: bloom, tia nắng, vệt sáng, loá ống kính
fragment float4 enbFx(VOut in [[stage_in]], texture2d<float> src [[texture(0)]],
                      constant P &p [[buffer(0)]]) {
    float3 c = src.sample(smp, in.uv).rgb * p.bloom;
    if (p.rays > 0.0) {
        float2 step = (float2(p.sunX, 0.05) - in.uv) / 16.0;
        float2 uv = in.uv;
        float3 sum = 0.0;
        float w = 1.0;
        for (int i = 0; i < 16; i++) {
            uv += step;
            sum += src.sample(smp, uv).rgb * w;
            w *= 0.9;
        }
        c += sum * p.rays * 0.08;
    }
    if (p.streak > 0.0) {
        float3 sum = 0.0;
        for (int i = -8; i <= 8; i++)
            sum += src.sample(smp, in.uv + float2(i * 0.012, 0)).rgb * (1.0 - abs(i) / 9.0);
        c += sum * float3(0.5, 0.7, 1.0) * p.streak * 0.12;
    }
    if (p.flare > 0.0) {
        float2 m = 1.0 - in.uv;
        c += (src.sample(smp, mix(float2(0.5), m, 0.7)).rgb * float3(1.0, 0.7, 0.5)
            + src.sample(smp, mix(float2(0.5), m, 1.4)).rgb * float3(0.5, 0.7, 1.0)) * p.flare;
    }
    return float4(c, 1);
}

fragment float4 enbFinal(VOut in [[stage_in]], texture2d<float> src [[texture(0)]],
                         texture2d<float> fx [[texture(1)]], texture2d<float> lut [[texture(2)]],
                         constant P &p [[buffer(0)]]) {
    if (in.uv.y < p.box || in.uv.y > 1.0 - p.box) return float4(0, 0, 0, 1);
    float2 px = 1.0 / float2(src.get_width(), src.get_height());
    float3 m = src.sample(smp, in.uv).rgb;
    if (p.sharp > 0.0) {
        float3 a = (src.sample(smp, in.uv + float2(px.x, 0)).rgb + src.sample(smp, in.uv - float2(px.x, 0)).rgb +
                    src.sample(smp, in.uv + float2(0, px.y)).rgb + src.sample(smp, in.uv - float2(0, px.y)).rgb) * 0.25;
        float lim = 0.06 + 0.08 * p.sharp;
        m = saturate(m + clamp((m - a) * p.sharp * 2.0, -lim, lim));
    }
    float3 c = pow(m, float3(2.2)) * p.expo;
    if (p.hasFx > 0.5) c += fx.sample(smp, in.uv).rgb;

    float r = max(1.0 - p.shoulder, 0.001);
    float3 over = max(c - p.shoulder, 0.0);
    c = min(c, float3(p.shoulder)) + r * over / (over + r);
    c = pow(saturate(c), float3(1.0 / 2.2));

    float h = p.dehaze * 0.1;
    c = saturate((c - h) / (1.0 - h));
    float l = dot(c, LUMA);
    c += p.lift * l * (1.0 - l) * (1.0 - l);
    c = (c - 0.5) * p.contrast + 0.5;
    c *= float3(1.0 + p.temp * 0.1, 1.0, 1.0 - p.temp * 0.1);
    l = dot(c, LUMA);
    float chroma = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
    c = mix(float3(l), c, p.sat * (1.0 + p.vib * (1.0 - saturate(chroma))));

    if (p.hasLut > 0.5) {
        float3 k = saturate(c);
        float b = k.b * 15.0, s0 = floor(b), s1 = min(s0 + 1.0, 15.0);
        float2 uv = float2((k.r * 15.0 + 0.5) / 256.0, (k.g * 15.0 + 0.5) / 16.0);
        c = mix(lut.sample(smp, uv + float2(s0 / 16.0, 0)).rgb,
                lut.sample(smp, uv + float2(s1 / 16.0, 0)).rgb, b - s0);
    }

    float2 d = in.uv - 0.5;
    c *= 1.0 - p.vignette * dot(d, d) * 2.0;
    return float4(saturate(c), 1);
}
