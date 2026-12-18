/* Compiled by Metal at startup, so an installed Magic needs neither the
 * Xcode shader compiler nor a separately installed .metallib. */
#define MSL(...) #__VA_ARGS__
static NSString *shaderSource = @"#include <metal_stdlib>\n" MSL(
using namespace metal;
struct ScreenPrimitive {
    packed_short4 box;
    uint style;
};
struct ScreenStyle {
    uint color;
    ushort pattern, kind;
    short2 third;
};
struct Vertex {
    float4 position [[position]];
    half4 color [[flat]];
    uint pattern [[flat]];
    float dash;
};

vertex Vertex geometry(uint corner [[vertex_id]], uint index [[instance_id]],
        device const ScreenPrimitive *items [[buffer(0)]], constant int2 &size [[buffer(1)]],
        device const ScreenStyle *styles [[buffer(2)]]) {
    ScreenPrimitive p = items[index];
    ScreenStyle s = styles[p.style];
    int4 b = int4(short4(p.box));
    uint kind = s.kind, rgba = s.color, pattern = s.pattern;
    float2 uv = float2(corner & 1, corner >> 1);
    float2 a = float2(b.xy), z = float2(b.zw);
    float2 pos;
    float dash = 0;
    if (kind == 1) {
        float len = length(z-a);
        float2 d = len > 0 ? (z-a)/len : float2(1,0);
        dash = uv.x * (len + 1);
        pos = a + 0.5 + d * (dash - 0.5) + float2(-d.y,d.x) * (uv.y - 0.5);
    } else if (kind == 2) {
        pos = corner == 0 ? a : corner == 1 ? z : float2(s.third);
    } else {
        pos = mix(min(a,z), max(a,z)+1, uv);
    }
    float2 ndc = (pos / float2(size) * 2 - 1) * float2(1,-1);
    half4 color = half4((rgba>>16)&255, (rgba>>8)&255, rgba&255, rgba>>24) / 255.0h;
    return {float4(ndc,0,1), color, kind == 1 ? (pattern | 256u) : pattern, dash};
}

fragment half4 paint(Vertex v [[stage_in]], device const uchar *rows [[buffer(0)]]) {
    uint2 xy = uint2(v.position.xy);
    if (v.pattern & 256u) {
        if (v.pattern != 256u && !(v.pattern & (128u >> (uint(v.dash)&7)))) discard_fragment();
    } else if (v.pattern && !(rows[v.pattern*8+(xy.y&7)] & (1u << (xy.x&7))))
        discard_fragment();
    return v.color;
}

struct Glyph {
    float4 bounds;
    float2 origin, axis, viewport;
    uint color, count;
};
struct GlyphVertex {
    float4 position [[position]];
    float2 local;
};
vertex GlyphVertex glyphVertex(uint i [[vertex_id]], constant Glyph &g [[buffer(0)]]) {
    float2 p = mix(g.bounds.xy, g.bounds.zw, float2(i & 1, i >> 1));
    float2 xy = g.origin + p.x * g.axis + p.y * float2(g.axis.y, -g.axis.x);
    return {float4((xy / g.viewport * 2 - 1) * float2(1,-1), 0, 1), p};
}
// Test the original contours in font space. Even-odd fill preserves holes
// independently of winding and needs no tessellation at a new zoom level.
fragment half4 glyphPaint(GlyphVertex v [[stage_in]], constant Glyph &g [[buffer(0)]],
        device const float4 *edges [[buffer(1)]]) {
    bool inside = false;
    for (uint i = 0; i < g.count; i++) {
        float4 e = edges[i];
        if (v.local.y >= e.y && v.local.y < e.w &&
                v.local.x < e.x + (v.local.y - e.y) * e.z) inside = !inside;
    }
    if (!inside) discard_fragment();
    return half4((g.color>>16)&255, (g.color>>8)&255, g.color&255, 255) / 255.0h;
}

vertex float4 screen(uint i [[vertex_id]]) {
    return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1);
}
fragment half4 composite(float4 pos [[position]], texture2d<half> layout [[texture(0)]],
        texture2d<half> overlay [[texture(1)]]) {
    uint2 xy = uint2(pos.xy);
    half4 h = overlay.read(xy);
    return h + layout.read(xy) * (1.0h - h.a);
}
);
#undef MSL
