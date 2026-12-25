#include <metal_stdlib>
using namespace metal;

// Phải khớp thứ tự với struct bên app (toàn bộ là float)
struct ENBParams {
    float exposure;    // 0.9
    float shoulder;    // 0.7  (thấp hơn = nén sáng mạnh hơn)
    float shadowLift;  // 0.15
    float contrast;    // 1.03
    float saturation;  // 0.95
    float bloomAmount; // 0.15
    float sharpness;   // 0.3
    float vignette;    // 0.15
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

static float3 toLinear(float3 c) { return pow(saturate(c), float3(2.2)); }
static float3 toSRGB(float3 c)   { return pow(saturate(c), float3(1.0 / 2.2)); }

// Pass 1: lọc vùng sáng, vẽ vào texture 1/4 kích thước
fragment float4 enbBright(VOut in [[stage_in]],
                          texture2d<float> src [[texture(0)]]) {
    float3 c = toLinear(src.sample(smp, in.uv).rgb);
    return float4(c * smoothstep(0.75, 1.0, dot(c, LUMA)), 1);
}

// Pass 2 và 3: blur ngang (dir = 1,0) rồi dọc (dir = 0,1)
fragment float4 enbBlur(VOut in [[stage_in]],
                        texture2d<float> src [[texture(0)]],
                        constant float2 &dir [[buffer(0)]]) {
    float2 step = dir / float2(src.get_width(), src.get_height());
    float w[4] = {0.227, 0.316, 0.070, 0.0};
    float o[4] = {0.0, 1.385, 3.231, 0.0};
    float3 sum = src.sample(smp, in.uv).rgb * w[0];
    for (int i = 1; i < 3; i++) {
        sum += src.sample(smp, in.uv + step * o[i]).rgb * w[i];
        sum += src.sample(smp, in.uv - step * o[i]).rgb * w[i];
    }
    return float4(sum, 1);
}

// Pass 4: ghép và chỉnh ra màn hình
fragment float4 enbFinal(VOut in [[stage_in]],
                         texture2d<float> src [[texture(0)]],
                         texture2d<float> bloom [[texture(1)]],
                         constant ENBParams &p [[buffer(0)]]) {
    float2 px = 1.0 / float2(src.get_width(), src.get_height());
    float3 m = src.sample(smp, in.uv).rgb;

    // Làm nét có giới hạn biên độ để viền không gắt
    float3 n0 = src.sample(smp, in.uv + float2(px.x, 0)).rgb;
    float3 n1 = src.sample(smp, in.uv - float2(px.x, 0)).rgb;
    float3 n2 = src.sample(smp, in.uv + float2(0, px.y)).rgb;
    float3 n3 = src.sample(smp, in.uv - float2(0, px.y)).rgb;
    float3 diff = m - (n0 + n1 + n2 + n3) * 0.25;
    float3 lo = min(m, min(min(n0, n1), min(n2, n3)));
    float3 hi = max(m, max(max(n0, n1), max(n2, n3)));
    // Lọc nhiễu: so bản mờ rất nhẹ với bản mờ rộng hơn, nên hạt 1 điểm ảnh ít bị khuếch đại
    float3 soft = float3(0), wide = float3(0);
    for (int i = 0; i < 4; i++) {
        float2 d = float2((i & 1) ? 1.0 : -1.0, (i & 2) ? 1.0 : -1.0);
        soft += src.sample(smp, in.uv + d * px * 0.5).rgb * 0.25;
        wide += src.sample(smp, in.uv + d * px * 1.8).rgb * 0.25;
    }
    float edge = smoothstep(0.05, 0.18, dot(hi - lo, LUMA));
    // Nét toàn ảnh (soft - wide), thêm một lớp nữa ở cạnh rõ
    float detail = dot(soft - wide, LUMA) * 1.4 + dot(diff, LUMA) * 1.2 * edge;
    float3 base = clamp(m + detail * p.sharpness, lo - 0.05, hi + 0.05);
    base = saturate(base);

    float3 c = toLinear(base) * p.exposure
             + bloom.sample(smp, in.uv).rgb * p.bloomAmount;

    // Nén vùng sáng
    float r = max(1.0 - p.shoulder, 0.001);
    float3 over = max(c - p.shoulder, 0.0);
    c = min(c, float3(p.shoulder)) + r * over / (over + r);
    c = toSRGB(c);

    // Nâng vùng tối, tương phản, bão hoà
    float l = dot(c, LUMA);
    c += p.shadowLift * l * (1.0 - l) * (1.0 - l);
    c = (c - 0.5) * p.contrast + 0.5;
    c = mix(float3(dot(c, LUMA)), c, p.saturation);

    // Tối nhẹ bốn góc
    float2 d = in.uv - 0.5;
    c *= 1.0 - p.vignette * dot(d, d) * 2.0;

    return float4(saturate(c), 1);
}
