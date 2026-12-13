import SwiftUI

/// Precomputed per-node snapshot for `GraphEffectsOverlay`. Built only
/// when the graph, positions, selection, or lens filter changes — never
/// per frame — so the overlay canvas never allocates strings or runs
/// `node.depth(in:)` inside the render loop.
struct OverlayNodeSnapshot {
    let id: String
    let label: String
    let world: CGPoint
    let depth: Double
    let seed: Float
    let opacity: Double
    let isSelected: Bool
}

/// Precomputed focus target for selection halo, hover ring, or ambient
/// idle puff. Carries the exact degree-coupled world radius (5–64) so
/// overlay rings stay in lockstep with the Metal node discs.
struct OverlayFocusSnapshot {
    let id: String
    let label: String
    let world: CGPoint
    let depth: Double
    let worldRadius: CGFloat
    let seed: Float
    let fillColor: Color
}

/// Precomputed topology-bridge ring entry (Systems lens).
struct OverlayBridgeSnapshot {
    let id: String
    let world: CGPoint
    let depth: Double
    let worldRadius: CGFloat
    let seed: Float
}

/// Precomputed hit-test entry (front-to-back, already visibility- and
/// highlight-filtered) so `onContinuousHover` and taps execute in a
/// tight flat-array loop with ZERO Set allocations or dictionary reads.
struct HitTestEntry {
    let id: String
    let world: CGPoint
    let depth: Double
    let worldRadius: CGFloat
    let labelHalfWidth: CGFloat
    let labelHalfHeight: CGFloat
}

/// Spatial hash grid over `HitTestEntry` arrays for O(1) hover & tap
/// hit-testing even on 50,000-node atlases. Rebuilt alongside
/// `hitTestEntries` (never per pointer move).
struct HitTestSpatialGrid {
    struct CellKey: Hashable {
        let gx: Int
        let gy: Int
    }

    let cellSize: CGFloat
    private(set) var buckets: [CellKey: [Int]] = [:]
    private(set) var distinctDepths: [Double] = []

    init(cellSize: CGFloat = 256) {
        self.cellSize = cellSize
    }

    mutating func rebuild(from entries: [HitTestEntry]) {
        buckets.removeAll(keepingCapacity: true)
        var depthSet: Set<Int> = []
        var depths: [Double] = []
        let inv = 1.0 / cellSize
        for (idx, e) in entries.enumerated() {
            let key = CellKey(
                gx: Int(floor(e.world.x * inv)),
                gy: Int(floor(e.world.y * inv))
            )
            buckets[key, default: []].append(idx)
            // Quantize depth to 0.01 buckets so parallax lookup checks
            // only the ~3–8 distinct era planes present in the atlas.
            let q = Int((e.depth * 100.0).rounded())
            if depthSet.insert(q).inserted {
                depths.append(Double(q) / 100.0)
            }
        }
        distinctDepths = depths
    }

    /// Return the front-most matching node ID at `screenPoint` using
    /// exact parallax projection across every distinct depth plane.
    func hitTest(screenPoint: CGPoint,
                 entries: [HitTestEntry],
                 projection: GraphProjection,
                 slack: CGFloat = 4) -> String? {
        guard !entries.isEmpty else { return nil }
        let px = screenPoint.x
        let py = screenPoint.y

        // For small graphs or extreme zoom-out (where a 160pt label spans
        // many grid cells), a linear scan is faster and simpler.
        guard entries.count > 256, projection.camera.scale >= 0.08 else {
            for entry in entries {
                if Self.matches(entry, px: px, py: py, projection: projection, slack: slack) {
                    return entry.id
                }
            }
            return nil
        }

        let inv = 1.0 / cellSize
        let worldPadX = 160.0 / projection.camera.scale
        let worldPadY = 90.0 / projection.camera.scale
        let halfW = projection.viewSize.width * 0.5
        let halfH = projection.viewSize.height * 0.5
        let invScale = 1.0 / max(projection.camera.scale, 0.0001)

        var bestIndex = Int.max
        for depth in distinctDepths {
            let pf = GraphProjection.parallaxFactor(depth: depth)
            let wx = (px - halfW - projection.camera.tx * pf) * invScale
            let wy = (py - halfH - projection.camera.ty * pf) * invScale

            let minGX = Int(floor((wx - worldPadX) * inv))
            let maxGX = Int(floor((wx + worldPadX) * inv))
            let minGY = Int(floor((wy - worldPadY) * inv))
            let maxGY = Int(floor((wy + worldPadY) * inv))

            for gx in minGX...maxGX {
                for gy in minGY...maxGY {
                    guard let indices = buckets[CellKey(gx: gx, gy: gy)] else { continue }
                    for idx in indices {
                        // `entries` is ordered front-to-back; skip anything behind current best.
                        if idx >= bestIndex { break }
                        let entry = entries[idx]
                        if Self.matches(entry, px: px, py: py, projection: projection, slack: slack) {
                            bestIndex = idx
                            break
                        }
                    }
                }
            }
        }
        return bestIndex < entries.count ? entries[bestIndex].id : nil
    }

    @inline(__always)
    private static func matches(_ entry: HitTestEntry,
                                px: CGFloat,
                                py: CGFloat,
                                projection: GraphProjection,
                                slack: CGFloat) -> Bool {
        let s = projection.screenPoint(world: entry.world, depth: entry.depth)
        let dx = s.x - px
        let dy = s.y - py
        if abs(dx) > 160 || abs(dy) > 90 { return false }

        let tapR = projection.screenRadius(
            worldRadius: entry.worldRadius, depth: entry.depth) + slack
        if dx * dx + dy * dy < tapR * tapR {
            return true
        }
        return abs(dx) <= entry.labelHalfWidth && abs(dy) <= entry.labelHalfHeight
    }
}

/// Snapshot of an in-flight GPU-interpolated layout transition so the
/// lightweight SwiftUI overlays (≤140 visible labels, selection halo,
/// hover ring, bridge rings, hero images) ease in exact lockstep with
/// the GPU vertex shader's `easeOutQuart` curve — zero per-frame CPU
/// rebuilds of 50K-node arrays.
struct LayoutMorphState {
    let fromPositions: [String: CGPoint]
    let startTime: CFTimeInterval
    let duration: Double

    @inline(__always)
    func currentWorld(for id: String, target: CGPoint, now: CFTimeInterval) -> CGPoint {
        guard duration > 0 else { return target }
        let raw = (now - startTime) / duration
        guard raw < 1.0 else { return target }
        guard let from = fromPositions[id] else { return target }
        let c = max(0.0, raw)
        let alpha = CGFloat(1.0 - pow(1.0 - c, 4.0))
        return CGPoint(
            x: from.x + (target.x - from.x) * alpha,
            y: from.y + (target.y - from.y) * alpha
        )
    }
}

/// Reference-type backing store for all Metal & overlay buffers.
/// Passing a single object reference + integer revision counters to
/// `MetalContainer`, `GraphEffectsOverlay`, and `GraphHeroImagesOverlay`
/// keeps SwiftUI view diffing O(1) during pan, zoom, hover, and resize
/// instead of structurally comparing 50K-element arrays every frame.
@MainActor
final class GraphRenderData: ObservableObject {
    var nodes: [GraphRenderer.NodeRenderable] = []
    var edges: [GraphRenderer.EdgeRenderable] = []
    /// Per-edge `(srcNodeIndex, dstNodeIndex)` pairs matching `edges` order,
    /// used by the GPU vertex shader for fast selection dimming & morphing.
    var edgeEndpointIndices: [SIMD2<UInt32>] = []
    /// Compact 1-byte-per-node highlight flag table (1 = highlighted, 0 = dimmed).
    var highlightFlags: [UInt8] = []
    var isHighlightActive: Bool = false
    var specks: [GraphRenderer.SpeckRenderable] = []
    /// Active label candidates (either full visible set or O(|highlight|) slice).
    var labelCandidates: [OverlayNodeSnapshot] = []
    /// Cached full visible-set labels for O(1) restoration when clearing selection.
    var allLabelCandidates: [OverlayNodeSnapshot] = []
    var bridgeSnapshots: [OverlayBridgeSnapshot] = []
    var heroCandidates: [HeroNodeCandidate] = []
    var hitTestEntries: [HitTestEntry] = []
    /// All-nodes hit-test entries (ignoring highlight filter) for Connect mode
    /// and O(1) restoration when clearing selection.
    var connectHitTestEntries: [HitTestEntry] = []
    var hitTestGrid = HitTestSpatialGrid()
    var connectHitTestGrid = HitTestSpatialGrid()
    /// Active GPU layout morph state for lockstep overlay interpolation.
    var activeMorph: LayoutMorphState?
}

/// Unified high-speed SwiftUI `Canvas` overlay for the Metal renderer.
/// Consolidates what used to be five separate 120 Hz SwiftUI view-tree
/// overlays (ambient puff, bridge rings, hover ring, selection halo,
/// and up to 500 `ForEach` label pills) into ONE `Canvas` driven by
/// ONE adaptive-cadence `TimelineView`:
///   • Full display refresh (ProMotion 120 Hz) during pan, pinch, drag,
///     live resize, camera/layout animation, or active selection pulse.
///   • 30 Hz during gentle idle drift — visually identical to 120 Hz
///     for a 5 pt / 6 s sway while slashing CPU & battery ~75%.
///   • Unmounted / paused (0% CPU) when nothing needs drawing or when
///     the app is backgrounded / obscured.
struct GraphEffectsOverlay: View {
    let renderData: GraphRenderData
    let dataRevision: Int
    let selectedSnapshot: OverlayFocusSnapshot?
    let selectionPulseStart: TimeInterval?
    let hoveredSnapshot: OverlayFocusSnapshot?
    let ambientSnapshot: OverlayFocusSnapshot?
    let ambientStart: TimeInterval?
    let projection: GraphProjection
    let isInteractive: Bool
    let isPaused: Bool
    var reduceMotion: Bool = false

    private static let labelText = Color(white: 0.84)
    private static let selectionGold = JewelPalette.citrine
    private static let selectionPulseDuration: Double = 0.4
    private static let ambientPuffDuration: Double = 2.4
    /// Cap simultaneous on-screen label pills so mega-clusters stay
    /// both legible and 60–120 fps. Candidates are pre-sorted with the
    /// selected node first, then highest-degree hubs.
    private static let maxVisibleLabels = 140

    private var shouldShowLabels: Bool {
        (projection.camera.scale > 0.85 || selectedSnapshot != nil)
            && !renderData.labelCandidates.isEmpty
    }

    private var needsDrawing: Bool {
        shouldShowLabels
            || !renderData.bridgeSnapshots.isEmpty
            || selectedSnapshot != nil
            || hoveredSnapshot != nil
            || (selectedSnapshot == nil && ambientSnapshot != nil && ambientStart != nil)
    }

    var body: some View {
        let _ = dataRevision
        if needsDrawing && !isPaused {
            let pauseTimeline = isPaused || (reduceMotion && !isInteractive)
            let interval: TimeInterval? = isInteractive ? nil : (1.0 / 30.0)
            TimelineView(.animation(minimumInterval: interval, paused: pauseTimeline)) { _ in
                Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                    let t = reduceMotion ? 0.0 : GraphDrift.now()
                    let morph = renderData.activeMorph
                    let now = morph != nil ? CACurrentMediaTime() : 0
                    drawBridges(in: &context, size: size, t: t, morph: morph, now: now)
                    drawHoverRing(in: &context, size: size, t: t, morph: morph, now: now)
                    if !reduceMotion {
                        drawAmbientPuff(in: &context, size: size, t: t, morph: morph, now: now)
                    }
                    drawSelectionHalo(in: &context, size: size, t: t, morph: morph, now: now)
                    if shouldShowLabels {
                        drawLabels(in: &context, size: size, t: t, morph: morph, now: now)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    @inline(__always)
    private func driftOffset(seed: Float, time t: Double) -> CGPoint {
        reduceMotion ? .zero : GraphDrift.offset(seed: seed, time: t)
    }

    // MARK: - Bridge rings (Systems lens)

    private func drawBridges(in context: inout GraphicsContext,
                             size: CGSize,
                             t: Double,
                             morph: LayoutMorphState?,
                             now: CFTimeInterval) {
        let bridges = renderData.bridgeSnapshots
        guard !bridges.isEmpty else { return }
        let style = StrokeStyle(lineWidth: 1.2, dash: [3, 3])
        let color = Self.selectionGold.opacity(0.85)
        for bridge in bridges {
            let world = morph?.currentWorld(for: bridge.id, target: bridge.world, now: now) ?? bridge.world
            let base = projection.screenPoint(world: world, depth: bridge.depth)
            if base.x < -64 || base.x > size.width + 64
                || base.y < -64 || base.y > size.height + 64 {
                continue
            }
            let drift = driftOffset(seed: bridge.seed, time: t)
            let r = projection.screenRadius(worldRadius: bridge.worldRadius,
                                            depth: bridge.depth) + 4
            let rect = CGRect(x: base.x + drift.x - r,
                              y: base.y + drift.y - r,
                              width: r * 2,
                              height: r * 2)
            context.stroke(Path(ellipseIn: rect), with: .color(color), style: style)
        }
    }

    // MARK: - Hover ring (pointer devices)

    private func drawHoverRing(in context: inout GraphicsContext,
                               size: CGSize,
                               t: Double,
                               morph: LayoutMorphState?,
                               now: CFTimeInterval) {
        guard let hovered = hoveredSnapshot else { return }
        let world = morph?.currentWorld(for: hovered.id, target: hovered.world, now: now) ?? hovered.world
        let base = projection.screenPoint(world: world, depth: hovered.depth)
        let drift = driftOffset(seed: hovered.seed, time: t)
        let r = projection.screenRadius(worldRadius: hovered.worldRadius,
                                        depth: hovered.depth) + 5
        let rect = CGRect(x: base.x + drift.x - r,
                          y: base.y + drift.y - r,
                          width: r * 2,
                          height: r * 2)
        let path = Path(ellipseIn: rect)
        context.fill(path, with: .color(hovered.fillColor.opacity(0.18)))
        context.stroke(path, with: .color(.white.opacity(0.45)), lineWidth: 1)
    }

    // MARK: - Ambient idle puff

    private func drawAmbientPuff(in context: inout GraphicsContext,
                                 size: CGSize,
                                 t: Double,
                                 morph: LayoutMorphState?,
                                 now: CFTimeInterval) {
        guard selectedSnapshot == nil,
              let ambient = ambientSnapshot,
              let start = ambientStart else { return }
        let elapsed = t - start
        guard elapsed >= 0, elapsed <= Self.ambientPuffDuration else { return }

        let puff = CGFloat(sin(.pi * (elapsed / Self.ambientPuffDuration)))
        let world = morph?.currentWorld(for: ambient.id, target: ambient.world, now: now) ?? ambient.world
        let base = projection.screenPoint(world: world, depth: ambient.depth)
        let drift = GraphDrift.offset(seed: ambient.seed, time: t)
        let p = CGPoint(x: base.x + drift.x, y: base.y + drift.y)
        let baseRadius = projection.screenRadius(worldRadius: ambient.worldRadius,
                                                 depth: ambient.depth)
        let drawRadius = baseRadius * (1 + puff * 0.9)
        let rect = CGRect(x: p.x - drawRadius, y: p.y - drawRadius,
                          width: drawRadius * 2, height: drawRadius * 2)

        context.drawLayer { ctx in
            ctx.addFilter(.shadow(color: .black.opacity(0.55),
                                  radius: 2.5, x: 0, y: 4))
            ctx.fill(Path(ellipseIn: rect), with: .color(ambient.fillColor))
        }
        drawLitHighlight(in: &context, rect: rect)

        let ringR = drawRadius + 2 + puff * 2
        let ringRect = CGRect(x: p.x - ringR, y: p.y - ringR,
                              width: ringR * 2, height: ringR * 2)
        context.stroke(Path(ellipseIn: ringRect),
                       with: .color(.accentColor.opacity(0.55 * puff)),
                       lineWidth: 1.5)

        let fontSize: CGFloat = 10 + puff * 3
        let resolved = context.resolve(
            Text(ambient.label)
                .font(.system(size: fontSize).weight(.medium))
                .foregroundStyle(Self.labelText)
        )
        drawPill(in: &context,
                 text: resolved,
                 at: p,
                 padH: 6,
                 padV: 2,
                 fill: Color.black.opacity(0.45),
                 stroke: nil)
    }

    // MARK: - Selection halo + core + orbital sparks

    private func drawSelectionHalo(in context: inout GraphicsContext,
                                   size: CGSize,
                                   t: Double,
                                   morph: LayoutMorphState?,
                                   now: CFTimeInterval) {
        guard let sel = selectedSnapshot else { return }
        let world = morph?.currentWorld(for: sel.id, target: sel.world, now: now) ?? sel.world
        let base = projection.screenPoint(world: world, depth: sel.depth)
        let drift = driftOffset(seed: sel.seed, time: t)
        let screen = CGPoint(x: base.x + drift.x, y: base.y + drift.y)

        // Selected node ignores the depth size cue — reads as foreground.
        let baseRadius = sel.worldRadius * projection.zoomFactor
        let pulse: CGFloat = {
            guard let start = selectionPulseStart else { return 0 }
            let elapsed = t - start
            guard elapsed >= 0, elapsed <= Self.selectionPulseDuration else { return 0 }
            let raw = elapsed / Self.selectionPulseDuration
            // easeOut
            return CGFloat((1 - raw) * (1 - raw))
        }()
        let nodeRadius = baseRadius * (1 + pulse)
        let breath = 1.0 + 0.18 * sin(t * 1.3)

        // 1. Four concentric translucent gold glow rings (largest first).
        let rings: [(CGFloat, Double)] = [
            (nodeRadius + 30 * CGFloat(breath), 0.04),
            (nodeRadius + 18 * CGFloat(breath), 0.10),
            (nodeRadius + 10 * CGFloat(breath), 0.22),
            (nodeRadius + 4  * CGFloat(breath), 0.42),
        ]
        for (r, alpha) in rings {
            let rect = CGRect(x: screen.x - r, y: screen.y - r,
                              width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: rect),
                         with: .color(Self.selectionGold.opacity(alpha)))
        }

        // 2. Core disc with hard shadow + lit-from-upper-left highlight.
        let coreRect = CGRect(x: screen.x - nodeRadius, y: screen.y - nodeRadius,
                              width: nodeRadius * 2, height: nodeRadius * 2)
        context.drawLayer { ctx in
            ctx.addFilter(.shadow(color: .black.opacity(0.6),
                                  radius: 2, x: 0, y: 5))
            ctx.fill(Path(ellipseIn: coreRect), with: .color(sel.fillColor))
        }
        drawLitHighlight(in: &context, rect: coreRect)

        // 3. Six slow orbital sparks.
        for i in 0..<6 {
            let baseAngle = Double(i) / 6.0 * .pi * 2
            let angle = baseAngle + t * 0.7
            let wobble = sin(t * 2.1 + Double(i)) * 1.2
            let orbitR = nodeRadius + 14 + CGFloat(wobble)
            let sparkPulse = 0.55 + 0.35 * sin(t * 1.7 + Double(i) * 0.9)
            let sx = screen.x + orbitR * CGFloat(cos(angle))
            let sy = screen.y + orbitR * CGFloat(sin(angle))
            let sr: CGFloat = 1.4
            let sparkRect = CGRect(x: sx - sr, y: sy - sr,
                                   width: sr * 2, height: sr * 2)
            context.fill(Path(ellipseIn: sparkRect),
                         with: .color(Self.selectionGold.opacity(sparkPulse * 0.7)))
        }
    }

    // MARK: - Labels

    private func drawLabels(in context: inout GraphicsContext,
                            size: CGSize,
                            t: Double,
                            morph: LayoutMorphState?,
                            now: CFTimeInterval) {
        let xMin: CGFloat = -120
        let xMax = size.width + 120
        let yMin: CGFloat = -40
        let yMax = size.height + 40

        var drawn = 0
        var deferredSelected: (OverlayNodeSnapshot, CGPoint)?

        for hit in renderData.labelCandidates {
            let world = morph?.currentWorld(for: hit.id, target: hit.world, now: now) ?? hit.world
            let base = projection.screenPoint(world: world, depth: hit.depth)
            if base.x < xMin || base.x > xMax || base.y < yMin || base.y > yMax {
                continue
            }
            let drift = driftOffset(seed: hit.seed, time: t)
            let pos = CGPoint(x: base.x + drift.x, y: base.y + drift.y)
            if hit.isSelected {
                deferredSelected = (hit, pos)
                continue
            }
            if drawn >= Self.maxVisibleLabels { continue }
            drawn += 1

            let resolved = context.resolve(
                Text(hit.label)
                    .font(.system(size: 10))
                    .foregroundStyle(Self.labelText.opacity(hit.opacity))
            )
            drawPill(in: &context,
                     text: resolved,
                     at: pos,
                     padH: 5,
                     padV: 2,
                     fill: Color.black.opacity(0.48),
                     stroke: nil)
        }

        if let (sel, pos) = deferredSelected {
            let resolved = context.resolve(
                Text(sel.label)
                    .font(.system(size: 11).weight(.semibold))
                    .foregroundStyle(Self.labelText)
            )
            drawPill(in: &context,
                     text: resolved,
                     at: pos,
                     padH: 6,
                     padV: 2,
                     fill: Self.selectionGold.opacity(0.32),
                     stroke: Self.selectionGold.opacity(0.75))
        }
    }

    // MARK: - Shared drawing helpers

    private func drawLitHighlight(in context: inout GraphicsContext, rect: CGRect) {
        let center = CGPoint(x: rect.midX - rect.width * 0.22,
                             y: rect.midY - rect.height * 0.22)
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: .white.opacity(0.55), location: 0.0),
                    .init(color: .white.opacity(0.18), location: 0.35),
                    .init(color: .white.opacity(0.0),  location: 0.85),
                ]),
                center: center,
                startRadius: 0,
                endRadius: rect.width * 0.7
            )
        )
    }

    private func drawPill(in context: inout GraphicsContext,
                          text: GraphicsContext.ResolvedText,
                          at center: CGPoint,
                          padH: CGFloat,
                          padV: CGFloat,
                          fill: Color,
                          stroke: Color?) {
        let textSize = text.measure(in: CGSize(width: 240, height: 40))
        let w = textSize.width + padH * 2
        let h = textSize.height + padV * 2
        let pillRect = CGRect(x: center.x - w / 2,
                              y: center.y - h / 2,
                              width: w,
                              height: h)
        let capsule = Path(roundedRect: pillRect, cornerRadius: h / 2)
        // Cheap drop-shadow offset pill (no offscreen CoreAnimation
        // blur pass — orders of magnitude faster on 100+ pills).
        let shadowRect = pillRect.offsetBy(dx: 0, dy: 1.5)
        context.fill(Path(roundedRect: shadowRect, cornerRadius: h / 2),
                     with: .color(.black.opacity(0.45)))
        context.fill(capsule, with: .color(fill))
        if let stroke {
            context.stroke(capsule, with: .color(stroke), lineWidth: 1)
        }
        context.draw(text, at: center, anchor: .center)
    }
}
