import Foundation

/// Embedded Metal shader source for the high-speed GPU renderer.
/// Compiled once per process via `GraphMetalPipelineCache` using
/// `device.makeLibrary(source:options:)` so we don't depend on
/// SwiftPM's `.metal` resource pipeline.
///
/// Key GPU optimizations:
///   • Edges are uploaded as compact 48-byte `EdgeInstance` records
///     and evaluated as instanced `.lineStrip` quadratic Béziers
///     directly in the vertex shader (12× less CPU upload bandwidth,
///     42% fewer vertices, dynamic LOD when zoomed out).
///   • Off-screen edges and invisible back-half node shadows are
///     culled in the vertex shader before trig / rasterization.
///   • All fragment shaders run in 16-bit `half` precision for 2× ALU
///     throughput and higher register occupancy on Apple Silicon GPUs.
enum GraphShaderSource {
    static let metal: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float4x4 worldToClip;
        // Viewport size in POINTS (not pixels). Used by the drift
        // wobble to translate node positions in screen-space, so the
        // wobble amplitude stays constant regardless of camera zoom.
        float2 viewportSize;
        float time;
        // Camera zoom factor — needed in-shader for the soft
        // zoom-coupled node radius (`sqrt(scale)` clamp).
        float scale;
        // Camera pan in points. The worldToClip matrix bakes the
        // FULL pan in; per-vertex parallax then subtracts a
        // depth-dependent share so deep nodes track the pan at 55%.
        float2 cameraTranslate;
        // Number of straight segments per Bézier edge (6 at normal
        // zoom, 3 at far-out LOD on huge graphs).
        float edgeSegments;
        // 1.0 = normal ambient drift wobble, 0.0 = Reduce Motion (still).
        float driftScale;
        // GPU-side layout morph factor (0..1 easeOutQuart) and enable flag.
        float morphT;
        float hasMorph;
        // GPU-side selection dimming flag and dimmed alpha multiplier.
        float hasHighlight;
        float dimOpacity;
    };

    // Per-node drift wobble. Returns a screen-space offset (in
    // points) derived from a per-node 0..1 seed and the wall-clock
    // time. Keep in sync with `GraphDrift.offset(seed:time:)`.
    inline float2 nodeDrift(float seed, float t, float driftScale) {
        if (driftScale <= 0.001) { return float2(0.0); }
        float pa = seed * 6.28318;
        float pb = fract(seed * 7.91) * 6.28318;
        float pc = fract(seed * 13.37) * 6.28318;
        float pd = fract(seed * 23.71) * 6.28318;
        float fa = 1.0 + fract(seed * 3.14) * 1.5;
        float fb = 1.4 + fract(seed * 5.93) * 1.5;
        float fc = 1.0 + fract(seed * 11.29) * 1.5;
        float fd = 1.4 + fract(seed * 19.47) * 1.5;
        float tt = t * 0.5;
        float wx = sin(tt * fa + pa) * 5.0 + sin(tt * fb + pb) * 3.0;
        float wy = cos(tt * fc + pc) * 5.0 + cos(tt * fd + pd) * 3.0;
        return float2(wx, wy) * driftScale;
    }

    // -------- Opaque indigo radial-gradient background pass --------
    // Painting the substrate inside Metal lets MTKView stay `isOpaque = true`,
    // avoiding full-screen alpha compositing every frame on Retina/OLED GPUs.

    struct BackgroundVertexOut {
        float4 position [[position]];
        float2 uv; // normalized 0..1 screen coords
    };

    vertex BackgroundVertexOut background_vertex(uint vid [[vertex_id]]) {
        // Fullscreen single-triangle trick (no vertex buffer needed).
        float2 pos = float2((vid == 1) ? 3.0 : -1.0,
                            (vid == 2) ? 3.0 : -1.0);
        BackgroundVertexOut out;
        out.position = float4(pos, 0.0, 1.0);
        out.uv = pos * 0.5 + 0.5;
        return out;
    }

    fragment half4 background_fragment(BackgroundVertexOut in [[stage_in]],
                                       constant Uniforms& u [[buffer(0)]]) {
        float2 delta = (in.uv - float2(0.5)) * u.viewportSize;
        float maxDim = max(u.viewportSize.x, u.viewportSize.y);
        float endR = max(maxDim * 0.85, 1.0);
        half t = half(clamp(length(delta) / endR, 0.0, 1.0));
        half3 inner = half3(0.08h, 0.10h, 0.28h);
        half3 outer = half3(0.02h, 0.02h, 0.05h);
        return half4(mix(inner, outer, t), 1.0h);
    }

    // Depth-aware parallax. Returns the screen-point correction that
    // pulls a node at `depth` (0 = deep past, 1 = present) back to
    // a `0.55 + 0.45 * depth` pan rate.
    inline float2 parallaxCorrection(float depth, constant Uniforms& u) {
        float pf = 0.55 + 0.45 * depth;
        return -(1.0 - pf) * u.cameraTranslate;
    }

    // Soft zoom coupling for node radii: screen radius = world radius ×
    // clamp(sqrt(scale), 0.55, 1.9). Returns the world-space radius
    // that projects to that screen radius.
    inline float zoomCoupledWorldRadius(float worldRadius, float scale) {
        float zf = clamp(sqrt(scale), 0.55, 1.9);
        return worldRadius * zf / max(scale, 0.0001);
    }

    // Translate a clip position by a screen-point offset.
    inline float4 offsetClip(float4 clip, float2 pts, constant Uniforms& u) {
        clip.xy += float2(pts.x * 2.0 / u.viewportSize.x,
                          -pts.y * 2.0 / u.viewportSize.y);
        return clip;
    }

    // -------- Edges (instanced GPU-evaluated quadratic Bézier line strips) --------

    struct EdgeInstance {
        float2 p0;
        float2 p1;
        float2 seeds;      // seed0, seed1
        float2 depths;     // depth0, depth1
        uchar4 color0;     // RGBA8
        uchar4 color1;     // RGBA8
        float  curveSign;  // +1 or -1
        float  _pad;
    };

    struct EdgeVertexOut {
        float4 position [[position]];
        half4  color;
    };

    vertex EdgeVertexOut edge_vertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     constant EdgeInstance* edges [[buffer(0)]],
                                     constant Uniforms& u [[buffer(1)]],
                                     constant uint2* edgeEndpoints [[buffer(2)]],
                                     constant uchar* nodeFlags [[buffer(3)]],
                                     constant float2* morphFrom [[buffer(4)]]) {
        EdgeInstance e = edges[iid];
        EdgeVertexOut out;

        uint2 ep = uint2(0, 0);
        if (u.hasMorph > 0.5 || u.hasHighlight > 0.5) {
            ep = edgeEndpoints[iid];
        }
        float2 p0 = e.p0;
        float2 p1 = e.p1;
        if (u.hasMorph > 0.5) {
            p0 = mix(morphFrom[ep.x], p0, u.morphT);
            p1 = mix(morphFrom[ep.y], p1, u.morphT);
        }

        // Cheap endpoint frustum cull BEFORE evaluating Bézier or trig.
        float2 par0 = parallaxCorrection(e.depths.x, u);
        float2 par1 = parallaxCorrection(e.depths.y, u);
        float4 clip0 = offsetClip(u.worldToClip * float4(p0, 0.0, 1.0), par0, u);
        float4 clip1 = offsetClip(u.worldToClip * float4(p1, 0.0, 1.0), par1, u);
        // Conservative margin covering max 6% curve bulge + 8pt drift.
        float span = max(abs(clip1.x - clip0.x), abs(clip1.y - clip0.y));
        float pad = 0.12 + 0.08 * span;
        if ((clip0.x < -1.0 - pad && clip1.x < -1.0 - pad) ||
            (clip0.x >  1.0 + pad && clip1.x >  1.0 + pad) ||
            (clip0.y < -1.0 - pad && clip1.y < -1.0 - pad) ||
            (clip0.y >  1.0 + pad && clip1.y >  1.0 + pad)) {
            out.position = float4(2.0, 2.0, 2.0, 1.0);
            out.color = half4(0.0h);
            return out;
        }

        float t = float(vid) / u.edgeSegments;
        float2 d = p1 - p0;
        float len = max(length(d), 1.0);
        float2 perp = float2(-d.y, d.x) / len;
        float2 ctrl = (p0 + p1) * 0.5 + perp * (len * 0.12 * e.curveSign);

        float mt = 1.0 - t;
        float2 worldPos = mt * mt * p0 + 2.0 * mt * t * ctrl + t * t * p1;
        float4 clip = u.worldToClip * float4(worldPos, 0.0, 1.0);

        float2 drift = mix(nodeDrift(e.seeds.x, u.time, u.driftScale),
                           nodeDrift(e.seeds.y, u.time, u.driftScale), t);
        float2 par = mix(par0, par1, t);
        out.position = offsetClip(clip, drift + par, u);

        half4 c0 = half4(e.color0) * (1.0h / 255.0h);
        half4 c1 = half4(e.color1) * (1.0h / 255.0h);
        if (u.hasHighlight > 0.5) {
            if (nodeFlags[ep.x] == 0) { c0.a *= half(u.dimOpacity); }
            if (nodeFlags[ep.y] == 0) { c1.a *= half(u.dimOpacity); }
        }
        out.color = mix(c0, c1, half(t));
        return out;
    }

    fragment half4 edge_fragment(EdgeVertexOut in [[stage_in]]) {
        return in.color;
    }

    // -------- Nodes (instanced discs) --------

    struct NodeVertexIn {
        float2 corner [[attribute(0)]];
    };

    struct NodeInstance {
        float2 center;
        // .x = world-space radius (depth size cue pre-baked).
        // .y = 0..1 hash seed for the drift wobble.
        float2 radius;
        // RGBA8 display color (depth desaturation + opacity + highlight baked).
        uchar4 color;
        float  depth;       // 0 deep past … 1 present
        float  lightFill;   // 1 = paint lit-from-upper-left radial highlight
        float  _pad;
    };

    struct NodeVertexOut {
        float4 position [[position]];
        half2  uv;
        half4  color;
        half   lightFill;
        half   shadowInner;
    };

    vertex NodeVertexOut node_vertex(NodeVertexIn in [[stage_in]],
                                     uint iid [[instance_id]],
                                     constant NodeInstance* instances [[buffer(2)]],
                                     constant Uniforms& u [[buffer(1)]],
                                     constant uchar* nodeFlags [[buffer(3)]],
                                     constant float2* morphFrom [[buffer(4)]]) {
        NodeInstance inst = instances[iid];
        NodeVertexOut out;

        float2 center = (u.hasMorph > 0.5)
            ? mix(morphFrom[iid], inst.center, u.morphT)
            : inst.center;

        float2 par = parallaxCorrection(inst.depth, u);
        float4 centerClip = offsetClip(u.worldToClip * float4(center, 0.0, 1.0), par, u);
        // Fast cull for far off-screen discs before trig.
        float zf = clamp(sqrt(u.scale), 0.55, 1.9);
        float screenR = inst.radius.x * zf;
        float padX = (screenR + 12.0) * 2.0 / max(u.viewportSize.x, 1.0);
        float padY = (screenR + 12.0) * 2.0 / max(u.viewportSize.y, 1.0);
        if (centerClip.x < -1.0 - padX || centerClip.x > 1.0 + padX ||
            centerClip.y < -1.0 - padY || centerClip.y > 1.0 + padY) {
            out.position = float4(2.0, 2.0, 2.0, 1.0);
            out.uv = half2(0.0h);
            out.color = half4(0.0h);
            out.lightFill = 0.0h;
            out.shadowInner = 0.0h;
            return out;
        }

        float worldR = screenR / max(u.scale, 0.0001);
        float2 worldPos = center + in.corner * worldR;
        float4 clip = u.worldToClip * float4(worldPos, 0.0, 1.0);
        float2 offset = nodeDrift(inst.radius.y, u.time, u.driftScale) + par;
        out.position = offsetClip(clip, offset, u);
        out.uv = half2(in.corner);
        half4 col = half4(inst.color) * (1.0h / 255.0h);
        half light = half(inst.lightFill);
        if (u.hasHighlight > 0.5 && nodeFlags[iid] == 0) {
            col.a *= half(u.dimOpacity);
            light = 0.0h;
        }
        out.color = col;
        out.lightFill = light;
        out.shadowInner = 0.0h;
        return out;
    }

    fragment half4 node_fragment(NodeVertexOut in [[stage_in]]) {
        half r = length(in.uv);
        half w = fwidth(r);
        half alpha = 1.0h - smoothstep(1.0h - w, 1.0h, r);
        if (alpha <= 0.0h) discard_fragment();
        half4 c = in.color;
        if (in.lightFill > 0.5h) {
            half d = distance(in.uv, half2(-0.44h, -0.44h)) * (1.0h / 1.4h);
            half h = d < 0.35h
                ? mix(0.55h, 0.18h, d * (1.0h / 0.35h))
                : mix(0.18h, 0.0h, clamp((d - 0.35h) * 2.0h, 0.0h, 1.0h));
            c.rgb = mix(c.rgb, half3(1.0h), h * c.a);
        }
        c.a *= alpha;
        return c;
    }

    // -------- Node depth shadows --------

    vertex NodeVertexOut node_shadow_vertex(NodeVertexIn in [[stage_in]],
                                            uint iid [[instance_id]],
                                            constant NodeInstance* instances [[buffer(2)]],
                                            constant Uniforms& u [[buffer(1)]],
                                            constant uchar* nodeFlags [[buffer(3)]],
                                            constant float2* morphFrom [[buffer(4)]]) {
        NodeInstance inst = instances[iid];
        NodeVertexOut out;

        // Cull back-half and invisible shadows BEFORE rasterization so
        // zero shadow fragments execute for nodes that cast no shadow.
        float depth = inst.depth;
        half colorAlpha = half(inst.color.w) * (1.0h / 255.0h);
        if (u.hasHighlight > 0.5 && nodeFlags[iid] == 0) {
            colorAlpha *= half(u.dimOpacity);
        }
        if (depth <= 0.5 || colorAlpha <= 0.02h) {
            out.position = float4(2.0, 2.0, 2.0, 1.0);
            out.uv = half2(0.0h);
            out.color = half4(0.0h);
            out.lightFill = 0.0h;
            out.shadowInner = 1.0h;
            return out;
        }

        float2 center = (u.hasMorph > 0.5)
            ? mix(morphFrom[iid], inst.center, u.morphT)
            : inst.center;

        float t = clamp((depth - 0.5) * 2.0, 0.0, 1.0);
        float shadowBlur  = 8.0 - 6.0 * t;      // points
        half  shadowAlpha = half(0.18 + 0.32 * t) * colorAlpha;
        float shadowDy    = 1.0 + 2.5 * t;      // points, downward

        float zf = clamp(sqrt(u.scale), 0.55, 1.9);
        float screenR = inst.radius.x * zf;
        float quadR = screenR + shadowBlur;

        float2 par = parallaxCorrection(depth, u);
        float4 centerClip = offsetClip(u.worldToClip * float4(center, 0.0, 1.0), par, u);
        float padX = (quadR + 12.0) * 2.0 / max(u.viewportSize.x, 1.0);
        float padY = (quadR + shadowDy + 12.0) * 2.0 / max(u.viewportSize.y, 1.0);
        if (centerClip.x < -1.0 - padX || centerClip.x > 1.0 + padX ||
            centerClip.y < -1.0 - padY || centerClip.y > 1.0 + padY) {
            out.position = float4(2.0, 2.0, 2.0, 1.0);
            out.uv = half2(0.0h);
            out.color = half4(0.0h);
            out.lightFill = 0.0h;
            out.shadowInner = 1.0h;
            return out;
        }

        float worldQuadR = quadR / max(u.scale, 0.0001);
        float2 worldPos = center + in.corner * worldQuadR;
        float4 clip = u.worldToClip * float4(worldPos, 0.0, 1.0);
        float2 offset = nodeDrift(inst.radius.y, u.time, u.driftScale)
                      + par
                      + float2(0.0, shadowDy);
        out.position = offsetClip(clip, offset, u);
        out.uv = half2(in.corner);
        out.color = half4(0.0h, 0.0h, 0.0h, shadowAlpha);
        out.lightFill = 0.0h;
        out.shadowInner = half(max(screenR - shadowBlur, 0.0) / quadR);
        return out;
    }

    fragment half4 node_shadow_fragment(NodeVertexOut in [[stage_in]]) {
        half r = length(in.uv);
        half a = (1.0h - smoothstep(in.shadowInner, 1.0h, r)) * in.color.a;
        if (a <= 0.003h) discard_fragment();
        return half4(0.0h, 0.0h, 0.0h, a);
    }

    // -------- Atmosphere specks --------

    struct SpeckInstance {
        float2 center;   // world
        float  radius;   // screen points (0.6 – 1.6)
        float  phase;    // twinkle phase
    };

    struct SpeckVertexOut {
        float4 position [[position]];
        half2  uv;
        half   alpha;
        half   inner;
    };

    vertex SpeckVertexOut speck_vertex(NodeVertexIn in [[stage_in]],
                                       uint iid [[instance_id]],
                                       constant SpeckInstance* instances [[buffer(2)]],
                                       constant Uniforms& u [[buffer(1)]]) {
        SpeckInstance inst = instances[iid];
        SpeckVertexOut out;
        float feather = 0.75;
        float quadR = inst.radius + feather;
        float worldQuadR = quadR / max(u.scale, 0.0001);
        float2 worldPos = inst.center + in.corner * worldQuadR;
        float4 clip = u.worldToClip * float4(worldPos, 0.0, 1.0);
        out.position = offsetClip(clip, parallaxCorrection(0.0, u), u);
        out.uv = half2(in.corner);
        float twinkle = 0.45 + 0.4 * sin(u.time * 0.6 + inst.phase);
        out.alpha = half(twinkle * 0.45);
        out.inner = half(inst.radius / quadR);
        return out;
    }

    fragment half4 speck_fragment(SpeckVertexOut in [[stage_in]]) {
        half r = length(in.uv);
        half a = (1.0h - smoothstep(in.inner, 1.0h, r)) * in.alpha;
        if (a <= 0.003h) discard_fragment();
        return half4(1.0h, 1.0h, 1.0h, a);
    }
    """
}
