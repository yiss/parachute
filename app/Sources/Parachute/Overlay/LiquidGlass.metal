#include <metal_stdlib>
using namespace metal;

// Liquid Glass drawn from the pixels behind it: a lens at the rim (content just outside the shape
// bends into the edge), frost, a little dispersion, adaptive tint, a specular rim lit from the top
// left with a fainter reflection opposite, an inner glow, and a soft shadow. Shapes are rounded
// rectangles in output pixels (origin top left), merged smoothly when they come close.

struct GlassShape {
    float4 rect;     // x, y, width, height (px)
    float radius;    // corner radius (px)
    float3 fade;     // darkness at the top (x) and the bottom (y) of the shape: Siri's dark fade
};

struct GlassParams {
    float2 size;        // output size (px)
    float2 bgOrigin;    // output (0,0) in background pixels
    float2 bgSize;      // background texture size (px)
    float scale;        // px per point
    int shapeCount;
    float bezel;        // width of the refracting rim (px)
    float refraction;   // displacement at the very edge (px)
    float frost;        // blur, as a mip level
    float dispersion;   // chromatic split, 0...0.2
    float tint;         // base darkening, 0...1
    float adapt;        // extra darkening over bright content, 0...1
    float lift;         // brightening (glass catches light), 0...0.2
    float specular;     // rim highlight strength
    float shadow;       // shadow opacity
    float merge;        // smooth-union radius (px)
    float2 light;       // direction the light comes from (unit, y down)
    float magnify;      // lens magnification at the centre, e.g. 0.04
    float edgeShade;    // darkening of the rim on the side away from the light
    float saturation;   // colour boost of what shows through, e.g. 1.2
    float glyphDark;    // 1 when the HUD's glyphs are dark (light content behind), else 0
    float glowIntensity;  // 0 = no glow
    float time;           // seconds, for the glow's drift
    float2 glowCenter;    // px
    float2 glowSize;      // px (width, height of the glow's ellipse)
    float4 glowColors[4];
};

// The busy glow: four soft colour blobs drifting around the pill, fading out well inside the
// window. It lies behind the glass, so the glass bends and frosts it like everything else.
static float3 glowAt(float2 p, constant GlassParams &g) {
    if (g.glowIntensity <= 0.0) return float3(0);
    float2 q = (p - g.glowCenter) / (g.glowSize * 0.5);
    float fade = 1.0 - smoothstep(0.2, 1.0, length(q));
    if (fade <= 0.0) return float3(0);
    float3 c = float3(0);
    for (int i = 0; i < 4; i++) {
        float a = g.time * (0.35 + 0.11 * i) + i * 1.7;
        float2 o = float2(cos(a) * (0.30 + 0.06 * i), sin(a * 1.3) * 0.22);
        float2 d = q - o;
        c += g.glowColors[i].rgb * exp(-dot(d, d) * 4.0);
    }
    // Normalised so overlapping blobs never burn to white.
    return c * (0.45 * fade * g.glowIntensity);
}

struct VSOut { float4 position [[position]]; };

vertex VSOut glassVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VSOut o;
    o.position = float4(p * float2(2, -2) + float2(-1, 1), 0, 1);
    return o;
}

static float sdRoundRect(float2 p, float4 r, float rad) {
    float2 c = r.xy + r.zw * 0.5;
    float2 h = r.zw * 0.5 - rad;
    float2 q = abs(p - c) - h;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - rad;
}

static float smin(float a, float b, float k) {
    if (k <= 0) return min(a, b);
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

static float scene(float2 p, constant GlassShape *shapes, constant GlassParams &g) {
    float d = 1e5;
    for (int i = 0; i < g.shapeCount; i++) {
        float s = sdRoundRect(p, shapes[i].rect, shapes[i].radius);
        d = (i == 0) ? s : smin(d, s, g.merge);
    }
    return d;
}

static float3 bg(texture2d<float> tex, sampler s, constant GlassParams &g, float2 p, float lod) {
    return tex.sample(s, (g.bgOrigin + p) / g.bgSize, level(lod)).rgb;
}

fragment float4 glassFragment(VSOut in [[stage_in]],
                              texture2d<float> tex [[texture(0)]],
                              constant GlassShape *shapes [[buffer(0)]],
                              constant GlassParams &g [[buffer(1)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 p = in.position.xy;
    float d = scene(p, shapes, g);

    // Shadow under the glass: soft, a little lower.
    float ds = scene(p - float2(0, 5 * g.scale), shapes, g);
    float shadowA = g.shadow * (1.0 - smoothstep(-4 * g.scale, 20 * g.scale, ds));
    float coverage = clamp(0.5 - d, 0.0, 1.0);
    float3 halo = glowAt(p, g);
    if (coverage <= 0.0) {
        // Outside the glass: the glow as soft, translucent light over the shadow.
        float ga = clamp(dot(halo, float3(0.3, 0.5, 0.2)) * 0.9, 0.0, 0.6);
        return float4(halo * 0.85, max(ga, shadowA));
    }

    // Outward normal and depth inside the shape.
    float e = 0.75;
    float2 n = normalize(float2(scene(p + float2(e, 0), shapes, g) - scene(p - float2(e, 0), shapes, g),
                                scene(p + float2(0, e), shapes, g) - scene(p - float2(0, e), shapes, g)) + 1e-6);
    float depth = max(-d, 0.0);

    // Lens: a dome. Flat in the middle, it bends harder towards the rim (circular arc), where the
    // content just outside the shape is pulled in; the middle is slightly magnified.
    float t = clamp(depth / g.bezel, 0.0, 1.0);
    float r = 1.0 - t;
    float lens = 1.0 - sqrt(max(0.0, 1.0 - r * r));
    float2 disp = n * g.refraction * pow(lens, 0.8);
    // Magnify towards the centre of the shape under this pixel.
    int nearest = 0;
    float best = 1e5;
    for (int i = 0; i < g.shapeCount; i++) {
        float sd = sdRoundRect(p, shapes[i].rect, shapes[i].radius);
        if (sd < best) { best = sd; nearest = i; }
    }
    float2 center = shapes[nearest].rect.xy + shapes[nearest].rect.zw * 0.5;
    disp += (center - p) * g.magnify;

    // Frosted, dispersed sample: a small disc of taps at the frost level.
    float3 col = float3(0);
    float radius = exp2(g.frost) * 0.9;
    const float2 taps[7] = { float2(0, 0), float2(1, 0), float2(-0.5, 0.866), float2(-0.5, -0.866),
                             float2(0.5, 0.866), float2(-1, 0), float2(0.5, -0.866) };
    for (int i = 0; i < 7; i++) {
        float2 q = p + disp + taps[i] * radius;
        float3 c;
        c.r = bg(tex, s, g, q + disp * g.dispersion, g.frost).r;
        c.g = bg(tex, s, g, q, g.frost).g;
        c.b = bg(tex, s, g, q - disp * g.dispersion, g.frost).b;
        col += c + glowAt(q, g) * 0.3;
    }
    col /= 7.0;

    float grey = dot(col, float3(0.2126, 0.7152, 0.0722));
    col = clamp(mix(float3(grey), col, g.saturation), 0.0, 1.0);

    // Tint: darker for the dark material (and over bright content when asked).
    // Local contrast for the glyphs: under white glyphs, bright patches are dimmed; under dark
    // glyphs, dark patches are lifted (the way the system glass keeps text readable).
    float3 local = bg(tex, s, g, p, 4.5);
    float lum = dot(local, float3(0.2126, 0.7152, 0.0722));
    float darken = clamp(g.tint + g.adapt * (1.0 - g.glyphDark) * smoothstep(0.45, 0.95, lum), 0.0, 0.92);
    float lighten = g.adapt * g.glyphDark * (1.0 - smoothstep(0.05, 0.55, lum)) * 0.6;
    col = col * (1.0 - darken) + g.lift * (1.0 - darken * 0.5);
    col = mix(col, float3(1.0), lighten);

    // Siri's fade: near black at the top of the shape, translucent at the bottom.
    float3 fade = shapes[nearest].fade;
    float fy = clamp((p.y - shapes[nearest].rect.y) / max(shapes[nearest].rect.w, 1.0), 0.0, 1.0);
    col *= 1.0 - mix(fade.x, fade.y, smoothstep(0.0, 1.0, fy));

    // Light on the glass: a sharp highlight where the rim faces the light, a softer glint on the
    // opposite rim, a faint edge all round, a darker band inside the rim away from the light (the
    // glass's thickness), and a soft sheen near the lit edge.
    float facing = dot(n, -g.light);
    float rim = 1.0 - smoothstep(0.0, 1.2 * g.scale, depth);
    float band = smoothstep(0.0, 2.0 * g.scale, depth) * (1.0 - smoothstep(2.0 * g.scale, 7.0 * g.scale, depth));
    float lit = pow(max(facing, 0.0), 3.0);
    float back = pow(max(-facing, 0.0), 3.0);
    col += g.specular * (rim * (0.12 + 0.88 * lit + 0.55 * back));
    col += g.specular * 0.10 * exp(-depth / (3.0 * g.scale)) * lit;
    col *= 1.0 - g.edgeShade * band * (0.35 + 0.65 * back);

    float3 outCol = col * coverage;
    float outA = coverage + shadowA * (1.0 - coverage);
    return float4(outCol, outA);
}
