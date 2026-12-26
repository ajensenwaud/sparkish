/// Shaders for `ChartSurface`: gradient area, glowing line and the pulsing dot at "now".
let chartShaders = """
#include <metal_stdlib>
using namespace metal;

struct ChartUniforms {
    float4 view;    // plot width, height, half line width, glow strength
    float4 time;    // left edge, visible span, top of scale, fill strength
    float4 color;
    float4 head;    // x, y (points), pulse 0…1, visible
};

constant float chartGlow = 9.0;

static float2 chartPoint(float2 p, constant ChartUniforms &u) {
    float v = clamp(p.y / u.time.z, 0.0, 1.0);
    return float2((p.x - u.time.x) / u.time.y * u.view.x, u.view.y - 1.5 - v * (u.view.y - 5.0));
}

static float4 chartClip(float2 p, constant ChartUniforms &u, float rightInset) {
    return float4(p.x / (u.view.x + rightInset) * 2 - 1, 1 - p.y / u.view.y * 2, 0, 1);
}

constant float chartInset = 8.0;

// Fades the oldest data out on the left and trims whatever is ahead of "now" on the right.
static float chartEdges(float x, constant ChartUniforms &u) {
    return smoothstep(0.0, 28.0, x) * saturate(u.view.x - x + 0.5);
}

struct ChartOut {
    float4 position [[position]];
    float2 p;
    float2 a [[flat]];
    float2 b [[flat]];
};

vertex ChartOut chartFillVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                const device float4 *segments [[buffer(0)]],
                                constant ChartUniforms &u [[buffer(1)]]) {
    float2 a = chartPoint(segments[iid].xy, u), b = chartPoint(segments[iid].zw, u);
    float2 p = (vid & 1) ? b : a;
    if (vid & 2) p.y = u.view.y;
    return { chartClip(p, u, chartInset), p, a, b };
}

fragment float4 chartFillFragment(ChartOut in [[stage_in]], constant ChartUniforms &u [[buffer(1)]]) {
    float h = 1 - in.p.y / u.view.y;
    float a = u.time.w * (0.06 + 0.94 * h * h + 0.25 * h) * chartEdges(in.p.x, u);
    return float4(u.color.rgb * a, a);
}

vertex ChartOut chartLineVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                const device float4 *segments [[buffer(0)]],
                                constant ChartUniforms &u [[buffer(1)]]) {
    float2 a = chartPoint(segments[iid].xy, u), b = chartPoint(segments[iid].zw, u);
    float2 d = b - a;
    float len = length(d);
    d = len > 1e-4 ? d / len : float2(1, 0);
    float r = u.view.z + chartGlow;
    float2 p = ((vid & 1) ? b + d * r : a - d * r) + float2(-d.y, d.x) * ((vid & 2) ? r : -r);
    return { chartClip(p, u, chartInset), p, a, b };
}

fragment float4 chartLineFragment(ChartOut in [[stage_in]], constant ChartUniforms &u [[buffer(1)]]) {
    float2 pa = in.p - in.a, ba = in.b - in.a;
    float d = length(pa - ba * saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6)));
    float aa = 0.5 * length(float2(dfdx(in.p.x), dfdy(in.p.y)));
    float core = 1 - smoothstep(u.view.z - aa, u.view.z + aa, d);
    float falloff = saturate(1 - max(d - u.view.z, 0.0) / chartGlow);
    float a = max(core, u.view.w * falloff * falloff * falloff) * chartEdges(in.p.x, u);
    return float4(u.color.rgb * a, a);
}

vertex ChartOut chartHeadVertex(uint vid [[vertex_id]], constant ChartUniforms &u [[buffer(1)]]) {
    float2 p = u.head.xy + (float2(vid & 1, vid >> 1) * 2 - 1) * 12.0;
    return { chartClip(p, u, chartInset), p, u.head.xy, u.head.xy };
}

fragment float4 chartHeadFragment(ChartOut in [[stage_in]], constant ChartUniforms &u [[buffer(1)]]) {
    float d = length(in.p - in.a);
    float r = u.view.z + 1.4;
    float core = 1 - smoothstep(r - 0.5, r + 0.5, d);
    float ring = (1 - smoothstep(r, r + 1.5 + 5.0 * u.head.z, d)) * 0.45 * (1 - u.head.z);
    float hot = 1 - smoothstep(0.0, r, d);
    float a = max(core, ring);
    return float4(mix(u.color.rgb, float3(1), hot * 0.7) * a, a);
}

"""
