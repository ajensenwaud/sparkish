/// Shaders for `StageSurface`: ray-marched Sparks on a reflective floor, plus QSFP light trails.
let stageShaders = """

struct StageUniforms {
    float4 eye;       // xyz, node count
    float4 forward;   // xyz, tan(half fov)
    float4 right;     // xyz, aspect
    float4 up;        // xyz, dark mode 0/1
    float4 lens;      // shift x, shift y, view width, view height (points)
};

struct StageNode {
    float4 place;     // xyz centre, churn phase
    float4 load;      // gpu 0…1, heat 0…1, memory 0…1, power 0…1
    float4 state;     // online 0…1, highlight 0…1, seed, unused
};

struct StageLink {
    float4 a;         // xyz, flow a→b 0…1
    float4 b;         // xyz, flow b→a 0…1
    float4 phase;     // a→b, b→a, unused, unused
};

constant float3 stageHalf = float3(0.75, 0.25, 0.75);
constant float stageRound = 0.055;

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

// Distance to the nearest and second nearest jittered cell centre; the difference outlines the cells.
static float3 cells(float2 p) {
    float2 id = floor(p), f = fract(p);
    float d1 = 8, d2 = 8, key = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        float2 g = float2(x, y);
        float h = hash21(id + g);
        float2 o = g + 0.5 + 0.42 * (float2(h, fract(h * 57.3)) * 2 - 1) - f;
        float d = dot(o, o);
        if (d < d1) { d2 = d1; d1 = d; key = h; } else if (d < d2) { d2 = d; }
    }
    return float3(sqrt(d1), sqrt(d2), key);
}

static float roundBox(float3 p) {
    float3 q = abs(p) - (stageHalf - stageRound);
    return length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0) - stageRound;
}

static bool slab(float3 o, float3 d, float3 h, thread float &tn, thread float &tf) {
    float3 inv = 1 / d, a = (-h - o) * inv, b = (h - o) * inv;
    float3 lo = min(a, b), hi = max(a, b);
    tn = max(max(lo.x, lo.y), lo.z);
    tf = min(min(hi.x, hi.y), hi.z);
    return tf > max(tn, 0.0);
}

// NVIDIA green when cool, amber when warm, red when hot.
static float3 heatColor(float h) {
    float3 cool = float3(0.42, 0.95, 0.10), warm = float3(1.0, 0.66, 0.08), hot = float3(1.0, 0.20, 0.08);
    return h < 0.5 ? mix(cool, warm, h * 2) : mix(warm, hot, h * 2 - 1);
}

static float3 shadeSpark(float3 p, float3 n, float3 rd, constant StageNode &node, bool dark, bool detail) {
    float online = node.state.x, util = node.load.x;
    float3 gold = mix(float3(0.42, 0.42, 0.43), float3(0.86, 0.70, 0.43), 0.25 + 0.75 * online);
    gold *= mix(0.6, 1.0, online);

    float3 key = normalize(float3(-0.45, 0.9, 0.55));
    float3 r = reflect(rd, n);
    // A soft overhead strip light and a horizon glow stand in for a studio environment map.
    float strip = smoothstep(0.15, 0.95, r.y) * (0.6 + 0.4 * smoothstep(0.7, 0.0, abs(r.x + 0.25)));
    if (n.y > 0.5) strip += 0.55 * smoothstep(0.9, -0.5, p.z + 0.5 * p.x);
    float ambient = dark ? 0.16 : 0.42;
    float3 c = gold * (ambient + (dark ? 0.42 : 0.55) * saturate(dot(n, key)) + (dark ? 0.40 : 0.35) * strip);
    c += gold * pow(1 - saturate(dot(n, -rd)), 4.0) * 0.35;
    // Fine sandblasted grain on the lid.
    if (detail && n.y > 0.5) c *= 0.97 + 0.06 * hash21(floor(p.xz * 260));

    if (n.z > 0.6) {
        float3 glow = heatColor(node.load.y);
        float2 q = p.xy;
        float2 edge = smoothstep(float2(0.70, 0.205), float2(0.675, 0.19), abs(q));
        float foam = edge.x * edge.y * step(-0.150, q.y);

        // Metal foam: the bright rims are metal, the dark pores let the light out.
        float3 big = detail ? cells(q * 17 + node.state.z) : float3(0.3, 0.6, 0.5);
        float pore = smoothstep(0.02, 0.30, big.y - big.x);
        float churn = 0.72 + 0.28 * sin(node.place.w * (0.7 + big.z) + big.z * 40);

        // The face doubles as a meter: lit from the left up to the GPU utilisation.
        float x = (q.x + 0.69) / 1.38;
        float lit = online * smoothstep(util + 0.035, util - 0.035, x) * smoothstep(0.0, 0.02, util);
        float front = online * exp(-pow((x - util) * 16, 2.0)) * smoothstep(0.0, 0.03, util);

        float3 metal = gold * (0.30 + 0.35 * (1 - pore));
        float3 inside = gold * 0.05 + glow * (0.05 * online + lit * churn * 1.15 + front * 0.6);
        float3 face = mix(metal + glow * lit * 0.30, inside, pore);
        face += float3(1.0, 0.95, 0.8) * lit * pore * pow(churn, 6.0) * 0.28;
        c = mix(c, face, foam);

        // Light bar under the foam: unified memory in use.
        float bar = smoothstep(0.012, 0.007, abs(q.y + 0.186)) * smoothstep(0.69, 0.685, abs(q.x));
        float filled = smoothstep(node.load.z + 0.004, node.load.z - 0.004, x);
        float3 violet = float3(0.66, 0.42, 1.0);
        c = mix(c, violet * (0.14 + 1.05 * filled) * online + 0.04, bar);
    }
    c += gold * node.state.y * 0.16;
    return c;
}

// Nearest Spark along a ray. rgb is premultiplied by the coverage in alpha, which antialiases the outline.
static float4 traceSparks(float3 ro, float3 rd, constant StageNode *nodes, int count,
                          bool dark, bool detail, float pixel, thread float &hitT) {
    float4 best = 0;
    hitT = 1e6;
    for (int i = 0; i < count; i++) {
        float3 o = ro - nodes[i].place.xyz;
        float tn, tf;
        if (!slab(o, rd, stageHalf + 0.02, tn, tf) || tn > hitT) continue;
        float t = max(tn, 0.0), nearest = 1e6, nearestT = t;
        for (int k = 0; k < 28 && t < tf; k++) {
            float d = roundBox(o + rd * t);
            if (d < nearest) { nearest = d; nearestT = t; }
            if (d < 0.0004) break;
            t += d;
        }
        float cover = saturate(1 - nearest / (pixel * nearestT));
        if (cover <= 0.0) continue;
        float3 p = o + rd * nearestT;
        float2 e = float2(0.001, 0);
        float3 n = normalize(float3(roundBox(p + e.xyy) - roundBox(p - e.xyy),
                                    roundBox(p + e.yxy) - roundBox(p - e.yxy),
                                    roundBox(p + e.yyx) - roundBox(p - e.yyx)));
        float3 c = shadeSpark(p, n, rd, nodes[i], dark, detail);
        best = float4(c * cover, cover) + best * (1 - cover);
        if (cover > 0.5) hitT = nearestT;
    }
    return best;
}

struct StageOut { float4 position [[position]]; float2 ndc; };

vertex StageOut stageVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2) * 2 - 1;
    return { float4(p, 0, 1), p };
}

fragment float4 stageFragment(StageOut in [[stage_in]], constant StageUniforms &u [[buffer(0)]],
                              constant StageNode *nodes [[buffer(1)]]) {
    bool dark = u.up.w > 0.5;
    int count = int(u.eye.w);
    float2 s = in.ndc - u.lens.xy;
    float3 ro = u.eye.xyz;
    float3 rd = normalize(u.forward.xyz + u.right.xyz * s.x * u.forward.w * u.right.w + u.up.xyz * s.y * u.forward.w);
    float pixel = 2 * u.forward.w * abs(dfdy(in.ndc.y)) * 0.5;

    // Floor, brightest around the fleet and falling away to the backdrop.
    float3 backdrop = dark ? float3(0.030, 0.034, 0.045) : float3(0.925, 0.932, 0.945);
    float3 c = backdrop;
    if (rd.y < -0.001) {
        float t = -ro.y / rd.y;
        float3 p = ro + rd * t;
        float reach = exp(-0.10 * p.z * p.z);
        c = mix(backdrop, dark ? float3(0.075, 0.082, 0.105) : float3(0.985, 0.988, 0.995), reach);

        // Faint survey dots give the floor scale.
        float2 g = (fract(p.xz * 2 + 0.5) - 0.5) / 2;
        float dotMask = smoothstep(0.016, 0.006, length(g)) * reach;
        c += (dark ? 0.09 : -0.10) * dotMask;

        for (int i = 0; i < count; i++) {
            float3 q = p - nodes[i].place.xyz;
            float2 away = max(abs(q.xz) - stageHalf.xz, 0.0);
            float d = length(away);
            c *= 1 - (dark ? 0.75 : 0.42) * exp(-d * 7);
            // Light spilling from the face grows with power draw.
            float ahead = max(q.z - stageHalf.z, 0.0);
            float front = length(float2(max(abs(q.x) - 0.6, 0.0), ahead));
            float spill = ahead / (front + 0.04) * exp(-front * 2.8) * nodes[i].state.x
                * smoothstep(0.0, 0.05, nodes[i].load.x) * (0.12 + 0.88 * nodes[i].load.w);
            float3 glow = heatColor(nodes[i].load.y);
            c = dark ? c + glow * spill * 0.42 : mix(c, glow, spill * 0.30);
        }

        float3 mirrored = float3(rd.x, -rd.y, rd.z);
        float tr;
        float4 reflection = traceSparks(p, mirrored, nodes, count, dark, true, pixel * 3, tr);
        if (reflection.a > 0) {
            float fade = (dark ? 0.34 : 0.20) * exp(-max(tr, 0.0) * 1.4);
            c = mix(c, reflection.rgb / reflection.a, fade * reflection.a);
        }
    }

    float t;
    float4 spark = traceSparks(ro, rd, nodes, count, dark, true, pixel, t);
    c = c * (1 - spark.a) + spark.rgb;

    // Vignette, and a touch of noise against banding.
    float2 v = in.ndc;
    c = mix(c, backdrop, 0.55 * smoothstep(0.75, 1.25, length(v * float2(0.85, 0.7))));
    c += (hash21(in.position.xy) - 0.5) / 255.0;
    return float4(saturate(c), 1);
}

struct TrailOut { float4 position [[position]]; float3 world; float side; float along; float flowAB [[flat]]; float flowBA [[flat]]; float2 phase [[flat]]; float span [[flat]]; };

static float3 trailPoint(constant StageLink &l, float t) {
    float3 a = l.a.xyz, b = l.b.xyz;
    float span = distance(a, b);
    float3 mid = (a + b) / 2 + float3(0, 0.55 + 0.16 * span, -0.25);
    return mix(mix(a, mid, t), mix(mid, b, t), t);
}

static float2 stageProject(float3 p, constant StageUniforms &u) {
    float3 rel = p - u.eye.xyz;
    float z = max(dot(rel, u.forward.xyz), 0.01) * u.forward.w;
    return float2(dot(rel, u.right.xyz) / (z * u.right.w), dot(rel, u.up.xyz) / z) + u.lens.xy;
}

constant int trailSteps = 48;
constant float trailWidth = 11.0;

vertex TrailOut trailVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                            constant StageUniforms &u [[buffer(0)]], constant StageLink *links [[buffer(1)]]) {
    constant StageLink &l = links[iid];
    float t = float(vid / 2) / trailSteps, side = (vid & 1) ? 1 : -1;
    float2 half_ = u.lens.zw / 2;
    float3 w = trailPoint(l, t);
    float2 p = stageProject(w, u) * half_;
    float2 d = normalize(stageProject(trailPoint(l, t + 0.01), u) * half_ - stageProject(trailPoint(l, t - 0.01), u) * half_);
    p += float2(-d.y, d.x) * side * trailWidth;
    return { float4(p / half_, 0, 1), w, side, t, l.a.w, l.b.w, l.phase.xy, distance(l.a.xyz, l.b.xyz) };
}

// A comet: sharp head, long tail, repeating along the trail.
static float comet(float x) {
    float f = fract(x);
    return pow(f, 7.0) * smoothstep(1.0, 0.97, f);
}

fragment float4 trailFragment(TrailOut in [[stage_in]], constant StageUniforms &u [[buffer(0)]],
                              constant StageNode *nodes [[buffer(1)]]) {
    float3 ray = in.world - u.eye.xyz;
    float far = length(ray);
    ray /= far;
    for (int i = 0; i < int(u.eye.w); i++) {
        float tn, tf;
        if (slab(u.eye.xyz - nodes[i].place.xyz, ray, stageHalf - 0.01, tn, tf) && tn < far - 0.02) return 0;
    }
    bool dark = u.up.w > 0.5;
    float d = abs(in.side) * trailWidth;
    float core = smoothstep(1.5, 0.6, d), glow = pow(saturate(1 - d / trailWidth), 3.0);
    float repeat = max(in.span * 0.8, 1.0);
    float ab = comet(in.along * repeat - in.phase.x) * smoothstep(0.0, 0.05, in.flowAB);
    float ba = comet((1 - in.along) * repeat - in.phase.y) * smoothstep(0.0, 0.05, in.flowBA);
    float3 pink = float3(0.95, 0.30, 0.75), cyan = float3(0.15, 0.80, 0.90);
    float busy = max(in.flowAB, in.flowBA);

    float base = core * 0.55 + glow * (0.10 + 0.30 * busy);
    float a = saturate(base + ab * (core + glow) + ba * (core + glow));
    float3 c = mix(pink, cyan, saturate(ba * 1.5 - ab));
    c = mix(c, float3(1), core * saturate(ab + ba) * (dark ? 0.75 : 0.35));
    a *= dark ? 1.0 : 0.9;
    return float4(c * a, a);
}
"""
