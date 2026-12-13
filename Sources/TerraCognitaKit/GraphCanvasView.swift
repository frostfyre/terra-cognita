import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

struct GraphCanvasView: View {
    @ObservedObject var store: GraphStore

    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastScaleValue: CGFloat = 1
    @State private var canvasSize: CGSize = .zero

    /// Active layout-change interpolation, when set. `effectivePosition`
    /// lerps each node from `from` toward `to` based on wallclock time.
    /// SwiftUI's `withAnimation` does not animate values read inside a
    /// `Canvas` draw closure, so we drive the transition explicitly off
    /// the 20 Hz TimelineView's tick by re-reading the wallclock each
    /// time the Canvas asks for a position.
    @State private var layoutTransition: LayoutTransition?

    struct LayoutTransition: Equatable {
        var from: [String: CGPoint]
        var to: [String: CGPoint]
        var startTime: TimeInterval
        var duration: TimeInterval
    }

    /// While the user is dragging a node, this holds its id.
    @State private var draggingNodeID: String?
    /// World-space position of the dragging node at drag start.
    /// During the drag we translate from this anchor by
    /// `value.translation / scale` so the node moves exactly with
    /// the finger (no parallax-induced jump when the drag begins).
    @State private var nodeDragStartWorld: CGPoint?
    /// While the user is panning (drag started on empty canvas), this
    /// holds the `offset` at the start of the drag so each onChanged
    /// frame can compute the new offset relative to it.
    @State private var panAnchor: CGSize?



    /// Currently hovered node id (iPad pointer / Mac mouse). Drives the
    /// soft hover ring drawn in the Canvas pass — gives pointer users
    /// the same "this is targetable" feedback touch users get via tap.
    @State private var hoveredNodeID: String?

    /// Cached hero images keyed by node id. Populated lazily when a
    /// node with a `hero:` attribute first enters the render loop and
    /// the canvas is zoomed in past `heroImageZoomThreshold`. Drawn
    /// clipped to the node circle in place of the flat color fill.
    @State private var heroImages: [String: Image] = [:]
    /// Tracks which hero loads are in flight so we don't kick off
    /// duplicate tasks on every frame.
    @State private var heroLoadInFlight: Set<String> = []
    /// Below this zoom level we just draw flat node fills. Above it,
    /// nodes with hero images swap their fill for the image disc.
    private let heroImageZoomThreshold: CGFloat = 1.3

    /// When nothing is selected, the canvas periodically "puffs" a random
    /// node so the graph feels alive and the eye gets surfaced to nodes
    /// it might not otherwise notice.
    @State private var ambientHighlightID: String?
    @State private var ambientHighlightStart: TimeInterval?
    private let ambientPuffDuration: Double = 2.4

    /// Selection halo / spark color. Warm gold to echo the app icon's
    /// "illuminated point" — distinct from the cooler `.accentColor`
    /// used by the ambient puff so the two states read differently.
    private let selectionGold = Color(red: 1.00, green: 0.78, blue: 0.30)

    /// Zoom clamps. `minScale` is generous enough to fit the largest
    /// atlases we expect on iPhone — the prior 0.25 floor wasn't far
    /// enough out to see a multi-hundred-node graph end-to-end.
    private let minScale: CGFloat = 0.1
    private let maxScale: CGFloat = 4.0

    /// Label text color — a warm-ish ~80% white. Pure `.primary`
    /// (full white) felt harsh on the indigo gradient; this sits
    /// slightly off-white so titles read as warm rather than clinical
    /// while still popping off the ~30–40% grey pills behind them.
    private let labelText = Color(white: 0.82)
    /// Owned by `GraphView` so the inspector panel can drive it too.
    @Binding var selectedNodeID: String?
    /// A node freshly written by `GraphStore.createNode`. The canvas
    /// pins it at its spawn world point, selects it, animates a frame
    /// onto it, and then clears the binding.
    @Binding var pendingNewNode: PendingNewNode?
    /// Optional node-visibility filter (lens). `nil` means show everything.
    /// Edges are visible only when both endpoints pass the filter.
    var visibleNodeFilter: ((Node) -> Bool)? = nil
    /// Fires when the user long-presses *empty* canvas (no node under
    /// the press point). Carries both world coordinates (so the host
    /// can spawn content at the press point) and screen coordinates
    /// (so the host can anchor a radial menu there).
    var onLongPressEmptyWorld: ((_ worldPoint: CGPoint, _ screenPoint: CGPoint) -> Void)?
    /// Fires when the user long-presses *on a node*. The host opens a
    /// radial menu anchored to the press point.
    var onLongPressNode: ((_ nodeID: String, _ screenPoint: CGPoint) -> Void)?
    /// Trigger for "fit to view" — when this binding's value changes,
    /// the canvas animates scale + offset to frame every currently-
    /// visible node. The host increments to request a refit.
    @Binding var frameAllPulse: Int
    /// Wall-clock time of the most recent selection. Drives the
    /// "selected node briefly doubles in size" pulse.
    @State private var selectionPulseStart: TimeInterval?

    private let selectionPulseDuration: Double = 0.4

    /// Cached node positions in world space. Rewritten when the graph
    /// changes (first to a circular seed, then to a force-directed layout
    /// once the background computation finishes).
    @State private var layout: [String: CGPoint] = [:]

    /// Handle on the currently-running force-directed compute. Captured so
    /// we can cancel it before kicking off a new pipeline (atlas switch,
    /// graph reload) — otherwise the old solver keeps running on a
    /// background thread, wastes CPU, and its stale result can race the
    /// new layout into the canvas. We check `task.isCancelled` after
    /// `.value` returns and discard the result if the task was cancelled
    /// while we were awaiting.
    @State private var layoutTask: Task<[String: CGPoint], Never>?
    /// The algorithm currently applied to `layout`. Surfaced upward
    /// so the toolbar Layout menu can show a checkmark next to the
    /// active row. `nil` before any layout pass has run.
    @Binding var layoutAlgorithm: LayoutAlgorithm?
    /// When true, every layout pass runs the iterative push-apart
    /// post-pass so no nodes overlap. Surfaced upward so the toolbar
    /// can drive the toggle directly.
    @Binding var noOverlap: Bool
    /// Pulse channel for "user picked a layout from the menu" — when
    /// this flips non-nil, the canvas runs `applyLayout(_:)` and
    /// resets it back to nil.
    @Binding var layoutRequest: LayoutAlgorithm?
    /// How many BFS hops from the selected node remain at full opacity.
    /// Per-atlas — persisted in `LayoutPersistence` and driven from the
    /// radial Hops dial.
    @Binding var highlightDepth: Int
    /// Source node id while a spatial "Connect" gesture is in flight.
    /// When non-nil:
    ///   • taps on a target node create an edge (`store.createEdge`)
    ///   • taps on empty canvas fire `onConnectDropEmpty` so the host
    ///     can spawn a new node seeded with a link to this source
    ///   • a rubber band is drawn from this source to the hover target
    /// Cleared after any commit or cancel.
    @Binding var connectingFromID: String?
    /// Fired when the user taps empty canvas while in Connect mode —
    /// the host (`GraphView`) opens `AddNodeSheet` seeded with a link
    /// to the source. Canvas clears `connectingFromID` before
    /// invoking so the sheet doesn't fight for taps.
    var onConnectDropEmpty: ((_ sourceID: String, _ worldPoint: CGPoint) -> Void)?
    /// Node ids that should be highlighted as topology bridges
    /// (Systems lens). Non-empty only when the Systems lens is
    /// active; rendered as a dashed gold ring outside the node fill.
    var bridgeNodeIDs: Set<String> = []

    /// Undirected adjacency, rebuilt when the graph changes. Used for the
    /// "dim everything outside the N-hop neighborhood of the selection".
    @State private var adjacency: [String: [String]] = [:]

    /// Nodes sorted back-to-front by depth (oldest era first). Rebuilt
    /// when the graph changes so we don't pay for an O(n log n) sort on
    /// every Canvas redraw.
    @State private var depthOrderedNodes: [Node] = []
    /// Cached per-node era depth and pre-desaturated base colors,
    /// eliminating repeated string parsing & HSB UIColor/NSColor
    /// allocations inside the 20 Hz Canvas loop and edge builder.
    @State private var nodeDepths: [String: Double] = [:]
    @State private var nodeDesaturatedColor: [String: Color] = [:]

    /// Deep-background specks (a sparse star-field) seeded once on
    /// appear. They drift in world space with the maximum parallax so
    /// they appear "behind" everything when the user pans.
    @State private var atmosphereSpecks: [AtmosphereSpeck] = []

    private struct AtmosphereSpeck {
        var x: CGFloat       // world x
        var y: CGFloat       // world y
        var radius: CGFloat  // 0.6 – 1.6 px
        var phase: Double    // twinkle phase
    }


    /// Opacity for nodes/edges outside the highlight set when a node is
    /// selected. 1.0 when no selection.
    private let dimOpacity: Double = 0.10

    /// Edges grouped by stroke color so the Canvas can issue one stroke
    /// per group instead of per edge.
    /// One edge stroke recorded for the render pass. Each edge gets
    /// its own gradient run from source node color → destination node
    /// color, so we no longer batch by uniform color. `curveSign` is
    /// +1 or -1 (derived from the edge id hash) so the quadratic
    /// curve always bends the same way for the same edge between
    /// frames — and A→B vs B→A bend opposite, keeping reciprocal
    /// edges visually distinct.
    private struct EdgeStroke {
        let from: CGPoint
        let to: CGPoint
        let colorFrom: Color
        let colorTo: Color
        let curveSign: CGFloat
    }

    /// Per-edge invariants — everything `edgeGroups` used to recompute
    /// per frame except for the screen positions, which depend on the
    /// per-frame drift wobble. Built once per (graph × selection ×
    /// highlight × lens) tuple in the body's outer scope; the
    /// per-frame loop walks these and just calls `toScreen` for the
    /// endpoints.
    ///
    /// On the heritage atlas this saved ~70% of the per-frame
    /// edge-render CPU — two color builds + `.desaturated(by:)` (a
    /// UIColor allocation + HSB roundtrip) × 1000 edges × 20 Hz adds
    /// up to a lot of garbage. Now those allocate once per state
    /// change and stick around.
    private struct EdgeStrokeRecipe {
        let sourceID: String
        let targetID: String
        let dA: Double
        let dB: Double
        let colorFrom: Color
        let colorTo: Color
        let curveSign: CGFloat
        let isBright: Bool
    }

    var body: some View {
        GeometryReader { geo in
            let highlight = highlightedNodeIDs()
            let visibleSet: Set<String>? = visibleNodeFilter.map { filter in
                Set(store.graph.nodes.values.filter(filter).map(\.id))
            }
            // Build the per-edge recipes (colors / depth / curveSign)
            // ONCE per body re-run — i.e. once per (graph × selection
            // × highlight × lens) change. The 20 Hz TimelineView
            // below only needs the screen positions, which it
            // computes via `edgeBatches(from:toScreen:)`. This is
            // the single biggest iOS-perf win on a large atlas.
            let edgeRecipes = buildEdgeRecipes(
                highlight: highlight,
                hasSelection: selectedNodeID != nil,
                visibleSet: visibleSet
            )

            // 20 Hz strikes the visual sweet spot for the slow drift +
            // halo + twinkle aesthetic — 30 Hz looked the same but cost
            // ~50% more CPU in profiling.
            TimelineView(.periodic(from: .now, by: 1.0 / 20.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 86400)

                Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let s = scale
                    let off = offset

                    // Ambient drift — sea-anemone style: each node has its
                    // own *frequency* per axis (not just phase), derived
                    // from hash bits, so the field looks fully independent.
                    // Angular velocities live in the 1–3 rad/sec range
                    // (period ~2-6s) and amplitudes are in screen pixels.
                    func driftFor(_ id: String) -> CGPoint {
                        let h = id.hashValue
                        let pa = Double(h & 0xFF) / 255.0 * 6.28318
                        let pb = Double((h >> 8) & 0xFF) / 255.0 * 6.28318
                        let pc = Double((h >> 16) & 0xFF) / 255.0 * 6.28318
                        let pd = Double((h >> 24) & 0xFF) / 255.0 * 6.28318
                        let fa = 1.0 + Double((h >> 32) & 0xFF) / 255.0 * 1.5
                        let fb = 1.4 + Double((h >> 40) & 0xFF) / 255.0 * 1.5
                        let fc = 1.0 + Double((h >> 48) & 0xFF) / 255.0 * 1.5
                        let fd = 1.4 + Double((h >> 56) & 0xFF) / 255.0 * 1.5
                        let x = sin(t * fa + pa) * 8.0 + sin(t * fb + pb) * 4.0
                        let y = cos(t * fc + pc) * 8.0 + cos(t * fd + pd) * 4.0
                        return CGPoint(x: x, y: y)
                    }

                    /// Parallax factor for a node at depth `d` (0 = deep, 1 = front).
                    /// Foreground tracks pan 1:1, deepest layer at ~55%.
                    func parallax(_ d: Double) -> CGFloat {
                        CGFloat(0.55 + 0.45 * d)
                    }

                    /// Project a world point to screen coordinates with
                    /// parallax (depth-aware offset) and ambient drift.
                    func toScreen(_ id: String, _ p: CGPoint, _ d: Double) -> CGPoint {
                        let drift = driftFor(id)
                        let pf = parallax(d)
                        return CGPoint(x: center.x + p.x * s + off.width * pf + drift.x,
                                       y: center.y + p.y * s + off.height * pf + drift.y)
                    }

                    let hasSelection = selectedNodeID != nil

                    // Background gradient is now a static SwiftUI
                    // `.background(RadialGradient(...))` underneath the
                    // Canvas — pulled out of the 20 Hz redraw and made
                    // unconditional so it still reads when zoomed past
                    // 1.5×. See the `.background` modifier below.
                    // Deep specks — only the ones that fall on-screen are
                    // drawn (off-screen culling cuts ~70% of the fills).
                    let speckParallax = parallax(0)
                    for speck in atmosphereSpecks {
                        let sx = center.x + speck.x * s + off.width * speckParallax
                        let sy = center.y + speck.y * s + off.height * speckParallax
                        if sx < -4 || sx > size.width + 4 ||
                           sy < -4 || sy > size.height + 4 { continue }
                        let twinkle = 0.45 + 0.4 * sin(t * 0.6 + speck.phase)
                        let r = CGFloat(speck.radius)
                        let rect = CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2)
                        context.fill(Path(ellipseIn: rect),
                                     with: .color(.white.opacity(twinkle * 0.45)))
                    }

                    // Edges — quadratic-curve linear gradient where
                    // each endpoint carries the rendered opacity and
                    // saturation of the node it connects to. The
                    // edge-wide `edgeAlpha` scales the whole stroke;
                    // dim layer draws first so bright (highlight-
                    // subnet) edges sit on top.
                    // TODO: surface lineWidth / alpha / curve amount
                    // in a Display Settings panel (planned).
                    let groups = edgeBatches(from: edgeRecipes,
                                             toScreen: toScreen)
                    let edgeLineWidth: CGFloat = 0.85
                    let edgeAlpha = 0.50
                    // Viewport bounds for culling — include a generous
                    // margin because curved edges can bulge outside
                    // the straight line between their endpoints.
                    let edgeCullMargin: CGFloat = 80
                    let edgeMinX = -edgeCullMargin
                    let edgeMinY = -edgeCullMargin
                    let edgeMaxX = size.width + edgeCullMargin
                    let edgeMaxY = size.height + edgeCullMargin
                    // Two passes (dim then bright) so highlight-subnet
                    // edges land on top. Per-endpoint opacity / desat
                    // is already baked into the gradient colors above.
                    // Viewport-cull each edge before the (expensive)
                    // linear-gradient stroke — at 10K+ edges this is
                    // the dominant render cost.
                    for stroke in (groups.dim + groups.bright) {
                        // Both endpoints share an off-screen half-plane?
                        // Skip — the segment can't cross the viewport.
                        if (stroke.from.x < edgeMinX && stroke.to.x < edgeMinX)
                            || (stroke.from.x > edgeMaxX && stroke.to.x > edgeMaxX)
                            || (stroke.from.y < edgeMinY && stroke.to.y < edgeMinY)
                            || (stroke.from.y > edgeMaxY && stroke.to.y > edgeMaxY) {
                            continue
                        }
                        let path = edgePath(stroke)
                        context.stroke(
                            path,
                            with: .linearGradient(
                                Gradient(colors: [
                                    stroke.colorFrom.opacity(edgeAlpha),
                                    stroke.colorTo.opacity(edgeAlpha)
                                ]),
                                startPoint: stroke.from,
                                endPoint: stroke.to
                            ),
                            lineWidth: edgeLineWidth
                        )
                    }

                    // Nodes — radius scales with degree (min 10, sqrt curve so
                    // hub nodes are clearly bigger without dwarfing leaves).
                    // Label visibility raised so labels only render once
                    // there's room (avoids the dense mass-of-text look).
                    let labelEnabled = s > 0.85
                    let selectionPulse: CGFloat = {
                        guard let start = selectionPulseStart else { return 0 }
                        let elapsed = t - start
                        guard elapsed >= 0, elapsed <= selectionPulseDuration else { return 0 }
                        let phase = elapsed / selectionPulseDuration
                        return CGFloat(sin(.pi * phase))
                    }()

                    // Idle-state ambient puff — only fires when nothing is
                    // selected. A sin curve scales the node radius up then
                    // back down over `ambientPuffDuration` seconds.
                    let ambientPuff: CGFloat = {
                        guard !hasSelection,
                              ambientHighlightID != nil,
                              let start = ambientHighlightStart else { return 0 }
                        let elapsed = t - start
                        guard elapsed >= 0, elapsed <= ambientPuffDuration else { return 0 }
                        let phase = elapsed / ambientPuffDuration
                        return CGFloat(sin(.pi * phase))
                    }()

                    // Defer the selected and currently-puffed nodes so they
                    // draw on top of everything else.
                    var deferredSelected: (Node, CGPoint, CGFloat)?
                    var deferredAmbient: (Node, CGPoint, CGFloat)?

                    // First pass — all non-deferred nodes, walked in
                    // depth order so the most "present" nodes overdraw
                    // older ones (DESIGN.md's "time as depth" idea).
                    // Node viewport-cull margin sized generously to keep
                    // hover rings + selection halos visible when the
                    // disc center is just off-screen. At 10K+ nodes
                    // this drops 90%+ of draws at any zoom level.
                    let nodeCullMargin: CGFloat = 64
                    let nodeMinX = -nodeCullMargin
                    let nodeMinY = -nodeCullMargin
                    let nodeMaxX = size.width + nodeCullMargin
                    let nodeMaxY = size.height + nodeCullMargin

                    for node in depthOrderedNodes {
                        if let visibleSet, !visibleSet.contains(node.id) { continue }
                        guard let worldPoint = effectivePosition(for: node.id) else { continue }
                        let depth = nodeDepths[node.id] ?? 0.55
                        let p = toScreen(node.id, worldPoint, depth)
                        let isSelected = selectedNodeID == node.id
                        let isAmbient = !hasSelection
                            && ambientHighlightID == node.id
                            && ambientPuff > 0.01
                        let baseRadius = radiusFor(nodeID: node.id)

                        if isSelected {
                            deferredSelected = (node, p, baseRadius)
                            continue
                        }
                        if isAmbient {
                            deferredAmbient = (node, p, baseRadius)
                            continue
                        }
                        // Viewport cull — selected + ambient nodes get
                        // deferred drawing before this check so they're
                        // never silently dropped even if the camera
                        // panned away from them.
                        if p.x < nodeMinX || p.x > nodeMaxX
                            || p.y < nodeMinY || p.y > nodeMaxY {
                            continue
                        }

                        let inHighlight = !hasSelection || highlight.contains(node.id)
                        // Depth cue: nodes from older eras shrink slightly,
                        // lose opacity, AND lose saturation, so the
                        // foreground is visually dominant and the past
                        // reads as "washed out memory" rather than just dim.
                        let depthSizeMul = 0.85 + 0.35 * CGFloat(depth)
                        let depthOpacityMul = 0.55 + 0.45 * depth
                        let drawRadius = baseRadius * depthSizeMul
                        let opacity = (inHighlight ? 1.0 : dimOpacity) * depthOpacityMul
                        let fill = (nodeDesaturatedColor[node.id] ?? nodeColor(node))
                            .opacity(opacity)
                        let rect = CGRect(x: p.x - drawRadius, y: p.y - drawRadius,
                                          width: drawRadius * 2, height: drawRadius * 2)

                        // Hover ring — soft halo under the fill so pointer
                        // users get the same "this is targetable" feedback
                        // touch users get via tap.
                        if hoveredNodeID == node.id {
                            let hoverR = drawRadius + 5
                            let hoverRect = CGRect(x: p.x - hoverR, y: p.y - hoverR,
                                                   width: hoverR * 2, height: hoverR * 2)
                            context.fill(Path(ellipseIn: hoverRect),
                                         with: .color(nodeColor(node).opacity(0.18)))
                            context.stroke(Path(ellipseIn: hoverRect),
                                           with: .color(.white.opacity(0.45)),
                                           lineWidth: 1)
                        }

                        // Hero image disc — only when zoomed in past the
                        // threshold AND a hero image is cached for this
                        // node. Replaces the flat fill; depth shadow
                        // still applied so the hero "lifts" with the
                        // node.
                        let useHero = scale > heroImageZoomThreshold
                            && heroImages[node.id] != nil
                        // Apply the 3D-ish radial highlight only on
                        // foreground (in-highlight) flat fills.
                        // Dimmed background nodes stay flat — they're
                        // meant to recede, and stacking a white-tinted
                        // overlay on top of a 10% opacity fill would
                        // just wash them out. Hero images own their
                        // own treatment so we skip them too. The
                        // highlight is drawn AFTER the shadowed base
                        // fill (outside the drawLayer + shadow filter)
                        // so the white-tinted gradient doesn't pick
                        // up its own dark shadow that visually cancels
                        // the lighten effect.
                        let lightFill = inHighlight && !useHero
                        let drawNodeFill: (inout GraphicsContext) -> Void = { ctx in
                            if useHero, let img = heroImages[node.id] {
                                ctx.clipToLayer { layerCtx in
                                    layerCtx.fill(Path(ellipseIn: rect),
                                                  with: .color(.black))
                                }
                                ctx.draw(img, in: rect)
                            } else {
                                ctx.fill(Path(ellipseIn: rect), with: .color(fill))
                            }
                        }

                        // Foreground nodes (depth > 0.5) get a drop shadow that
                        // sharpens + darkens as they approach the present. The
                        // back half of the depth axis stays flat — those nodes
                        // read as "memory," not as objects on a surface.
                        if depth > 0.5 {
                            let t = (depth - 0.5) / 0.5
                            let shadowRadius = 8.0 - 6.0 * t       // 8 → 2
                            let shadowAlpha  = 0.18 + 0.32 * t     // 0.18 → 0.50
                            let shadowDy     = 1.0 + 2.5 * t       // 1 → 3.5
                            context.drawLayer { ctx in
                                ctx.addFilter(.shadow(
                                    color: .black.opacity(shadowAlpha),
                                    radius: shadowRadius,
                                    x: 0,
                                    y: shadowDy
                                ))
                                var inner = ctx
                                drawNodeFill(&inner)
                            }
                        } else {
                            var inner = context
                            drawNodeFill(&inner)
                        }
                        if lightFill {
                            applyNodeHighlight(in: &context, rect: rect)
                        }

                        // Kick off a hero-image load if we haven't yet
                        // and the canvas is zoomed in enough to actually
                        // use it. Fire-and-forget; the cache mutation
                        // will trigger a redraw via @State.
                        if scale > heroImageZoomThreshold,
                           heroImages[node.id] == nil,
                           !heroLoadInFlight.contains(node.id),
                           node.attributes["hero"]?.isEmpty == false {
                            triggerHeroLoad(for: node)
                        }

                        // Bridge ring — dashed gold halo for nodes the
                        // Systems lens has flagged as topology
                        // bridges. Only painted when the Systems lens
                        // populated `bridgeNodeIDs`.
                        if bridgeNodeIDs.contains(node.id) {
                            let ringR = drawRadius + 4
                            let ringRect = CGRect(
                                x: p.x - ringR, y: p.y - ringR,
                                width: ringR * 2, height: ringR * 2
                            )
                            context.stroke(
                                Path(ellipseIn: ringRect),
                                with: .color(selectionGold.opacity(0.85)),
                                style: StrokeStyle(lineWidth: 1.2,
                                                   dash: [3, 3])
                            )
                        }

                        // Labels for background-pass nodes: only when
                        // zoomed in or part of an active highlight set.
                        let showLabel = inHighlight && (labelEnabled || hasSelection)
                        if showLabel {
                            let resolved = context.resolve(
                                Text(node.label)
                                    .font(.system(size: 10))
                                    .foregroundStyle(labelText.opacity(max(0.85, depthOpacityMul)))
                            )
                            drawLabelPill(
                                in: context,
                                text: resolved,
                                at: p,
                                fill: Color.black.opacity(0.40),
                                shadow: (color: .black.opacity(0.75),
                                         radius: 1.2, y: 1)
                            )
                        }
                    }

                    // Foreground pass — the idle-puffed node, drawn above
                    // every other background node so the spotlight reads.
                    // Hard drop shadow so it physically "lifts" off the canvas.
                    if let (node, p, baseRadius) = deferredAmbient {
                        let drawRadius = baseRadius * (1 + ambientPuff * 0.9)
                        let fill = nodeColor(node)
                        let rect = CGRect(x: p.x - drawRadius, y: p.y - drawRadius,
                                          width: drawRadius * 2, height: drawRadius * 2)
                        context.drawLayer { ctx in
                            ctx.addFilter(.shadow(
                                color: .black.opacity(0.55),
                                radius: 2.5,
                                x: 0,
                                y: 4
                            ))
                            ctx.fill(Path(ellipseIn: rect), with: .color(fill))
                        }
                        applyNodeHighlight(in: &context, rect: rect)

                        let r = drawRadius + 2 + ambientPuff * 2
                        let ring = CGRect(x: p.x - r, y: p.y - r,
                                          width: r * 2, height: r * 2)
                        context.stroke(Path(ellipseIn: ring),
                                       with: .color(.accentColor.opacity(0.55 * ambientPuff)),
                                       lineWidth: 1.5)

                        let fontSize: CGFloat = 10 + ambientPuff * 3
                        let resolved = context.resolve(
                            Text(node.label)
                                .font(.system(size: fontSize).weight(.medium))
                                .foregroundStyle(labelText)
                        )
                        drawLabelPill(
                            in: context,
                            text: resolved,
                            at: p,
                            fill: Color.black.opacity(0.45),
                            shadow: (color: .black.opacity(0.8),
                                     radius: 1.6, y: 1.5)
                        )
                    }

                    // Second pass — the selected node, drawn last so it sits
                    // on top of every edge, neighbor, and label. Treatment:
                    //   1. soft breathing halo (stacked translucent rings)
                    //   2. core fill (the node itself, pulsed)
                    //   3. sparse orbital sparks (very subtle, slow)
                    //   4. label
                    if let (node, p, baseRadius) = deferredSelected {
                        let nodeRadius = baseRadius * (1 + selectionPulse)

                        // --- Glow halo ---------------------------------
                        // Four concentric translucent fills approximate a
                        // soft radial gradient without any shader work.
                        // A slow `breath` keeps the halo from feeling static.
                        let breath = 1.0 + 0.18 * sin(t * 1.3)
                        let halo: [(CGFloat, Double)] = [
                            (nodeRadius + 4  * CGFloat(breath), 0.42),
                            (nodeRadius + 10 * CGFloat(breath), 0.22),
                            (nodeRadius + 18 * CGFloat(breath), 0.10),
                            (nodeRadius + 30 * CGFloat(breath), 0.04),
                        ]
                        // Largest first so smaller rings paint on top.
                        for (r, alpha) in halo.reversed() {
                            let glowRect = CGRect(x: p.x - r, y: p.y - r,
                                                  width: r * 2, height: r * 2)
                            context.fill(Path(ellipseIn: glowRect),
                                         with: .color(selectionGold.opacity(alpha)))
                        }

                        // --- Core ------------------------------------
                        // Hardest shadow on the canvas — the selected node
                        // is conceptually "most foreground" and should
                        // physically pop above the soft glow halo.
                        let fill = nodeColor(node)
                        let rect = CGRect(x: p.x - nodeRadius, y: p.y - nodeRadius,
                                          width: nodeRadius * 2, height: nodeRadius * 2)
                        context.drawLayer { ctx in
                            ctx.addFilter(.shadow(
                                color: .black.opacity(0.6),
                                radius: 2,
                                x: 0,
                                y: 5
                            ))
                            ctx.fill(Path(ellipseIn: rect), with: .color(fill))
                        }
                        applyNodeHighlight(in: &context, rect: rect)

                        // --- Orbital sparks --------------------------
                        // Six small specks orbit the node at ~9 sec/turn,
                        // each with a slow pulse so the system feels alive
                        // without looking like a game effect.
                        let sparkCount = 6
                        let orbitBase = nodeRadius + 14
                        for i in 0..<sparkCount {
                            let baseAngle = Double(i) / Double(sparkCount) * .pi * 2
                            let angle = baseAngle + t * 0.7
                            let wobble = sin(t * 2.1 + Double(i)) * 1.2
                            let orbitR = orbitBase + CGFloat(wobble)
                            let sx = p.x + orbitR * CGFloat(cos(angle))
                            let sy = p.y + orbitR * CGFloat(sin(angle))
                            let pulse = 0.55 + 0.35 * sin(t * 1.7 + Double(i) * 0.9)
                            let sr: CGFloat = 1.4
                            let sparkRect = CGRect(x: sx - sr, y: sy - sr,
                                                   width: sr * 2, height: sr * 2)
                            context.fill(Path(ellipseIn: sparkRect),
                                         with: .color(selectionGold.opacity(pulse * 0.7)))
                        }

                        // --- Label ----------------------------------
                        let labelScale: CGFloat = 1 + selectionPulse
                        let resolved = context.resolve(
                            Text(node.label)
                                .font(.system(size: 11 * labelScale).weight(.semibold))
                                .foregroundStyle(labelText)
                        )
                        drawLabelPill(
                            in: context,
                            text: resolved,
                            at: p,
                            fill: selectionGold.opacity(0.32),
                            stroke: selectionGold.opacity(0.75),
                            shadow: (color: .black.opacity(0.85),
                                     radius: 2, y: 2)
                        )
                    }
                }
            }
            .contentShape(Rectangle())
            .background(
                // Deep indigo → near-black radial field. Echoes the app
                // icon's gradient so the runtime reads as the same world
                // the user tapped to enter.
                RadialGradient(
                    colors: [
                        Color(red: 0.08, green: 0.10, blue: 0.28),
                        Color(red: 0.02, green: 0.02, blue: 0.05)
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: max(geo.size.width, geo.size.height) * 0.85
                )
                .ignoresSafeArea()
            )
            .background(
                MouseInputMonitor(
                    onScroll: { delta in
                        let factor = 1.0 + (delta * 0.0035)
                        let newScale = scale * factor
                        scale = max(minScale, min(maxScale, newScale))
                    },
                    onMiddleDrag: { dx, dy in
                        offset = CGSize(width: offset.width + dx,
                                        height: offset.height + dy)
                    }
                )
            )
            // Pinch wins when two fingers are detected — otherwise drag
            // (single-finger pan or node-drag) handles the gesture.
            // `.highPriorityGesture` is what makes pinch beat drag on
            // iPad; `.simultaneousGesture` alone wasn't enough — the
            // drag would still latch onto the first finger.
            .highPriorityGesture(pinchGesture())
            // `.simultaneousGesture` (instead of plain `.gesture`) so
            // pan doesn't have to outlast arbitration against the tap,
            // long-press, and contextMenu recognizers — that wait was
            // the residual iOS "delayed pan" feel even after the
            // minimumDistance drop to 1.
            .simultaneousGesture(nodeDragGesture(size: geo.size))
            .onTapGesture(coordinateSpace: .local) { point in
                handleTap(at: point, size: geo.size)
            }
            // Long-press on empty canvas → spatial node creation. The
            // press location is captured via a simultaneous zero-distance
            // drag because `LongPressGesture` alone doesn't expose its
            // location.
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.55, maximumDistance: 8)
                    .simultaneously(with: DragGesture(minimumDistance: 0,
                                                     coordinateSpace: .local))
                    .onEnded { value in
                        guard value.first == true,
                              let drag = value.second else { return }
                        if let nodeID = nodeAt(screenPoint: drag.startLocation,
                                               size: geo.size) {
                            // Long-press on a node → radial menu.
                            Haptics.tap(.medium)
                            onLongPressNode?(nodeID, drag.startLocation)
                            return
                        }
                        // Empty canvas → host opens a global radial.
                        let world = worldPoint(at: drag.startLocation,
                                               size: geo.size)
                        Haptics.tap(.soft)
                        onLongPressEmptyWorld?(world, drag.startLocation)
                    }
            )
            // `.contextMenu` triggers on right-click (macOS) but on
            // long-press on iOS — which would steal the gesture from
            // our radial-menu LongPressGesture. Gate to macOS so the
            // touch long-press lands on the radial wheel instead.
            #if os(macOS)
            .background {
                CanvasRightClickOverlay { point in
                    if let nodeID = nodeAt(screenPoint: point, size: geo.size) {
                        Haptics.tap(.medium)
                        onLongPressNode?(nodeID, point)
                    } else {
                        let world = worldPoint(at: point, size: geo.size)
                        Haptics.tap(.soft)
                        onLongPressEmptyWorld?(world, point)
                    }
                }
            }
            #endif
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let point):
                    let hit = nodeAt(screenPoint: point, size: geo.size)
                    if hit != hoveredNodeID { hoveredNodeID = hit }
                case .ended:
                    if hoveredNodeID != nil { hoveredNodeID = nil }
                }
            }
            .overlay(alignment: .topLeading) {
                // Connect-mode rubber band — drawn when the user has
                // armed the "Connect" radial wedge (or shift-dragged
                // out of a node on macOS). The line tracks from the
                // source node to the currently-hovered candidate so
                // the user gets a visible target preview. On iOS
                // without a hover, the rubber band only appears once
                // the user lands on a target via tap (effectively
                // moded "next tap"); on macOS / iPad with pointer
                // it follows the cursor in real time.
                connectRubberBand(in: geo.size)
                    .allowsHitTesting(false)
            }
            .onAppear {
                canvasSize = geo.size
                seedAtmosphereSpecks()
            }
            .onChange(of: geo.size) { _, newSize in canvasSize = newSize }
        }
        .task(id: store.graph.nodes.count) {
            await rebuildLayoutPipeline()
        }
        .task { await runAmbientCycle() }
        .onChange(of: selectedNodeID) { _, newValue in
            if newValue != nil {
                // Match the time domain used inside the Canvas closure
                // (timeline.date mod 86400) so `elapsed = t - start` is sane.
                selectionPulseStart = Date().timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 86400)
                frameHighlightedSubnet()
                // Cancel any in-flight ambient puff so it doesn't fight
                // the user's deliberate selection.
                ambientHighlightID = nil
                ambientHighlightStart = nil
                Haptics.tap(.light)
            }
        }
        .onChange(of: pendingNewNode) { _, newValue in
            guard let pending = newValue else { return }
            consumePendingNewNode(pending)
        }
        .onChange(of: frameAllPulse) { _, _ in
            // Yield once so the canvasSize binding is current if the
            // pulse came from a window-resize transient. With a
            // selection we frame the highlighted subnet centered on
            // it; otherwise we fit the whole visible graph.
            Task { @MainActor in
                await Task.yield()
                if selectedNodeID != nil {
                    frameHighlightedSubnet()
                } else {
                    frameAllVisible()
                }
            }
        }
        // Toolbar-driven layout switch.
        .onChange(of: layoutRequest) { _, newValue in
            guard let algorithm = newValue else { return }
            Task { @MainActor in
                await applyLayout(algorithm)
                layoutRequest = nil
            }
        }
        // Toolbar-driven no-overlap toggle. We only run the heavy
        // push-apart pass when turning ON — turning OFF just stops
        // future re-applies and leaves the canvas where it sits.
        .onChange(of: noOverlap) { oldValue, newValue in
            guard oldValue != newValue, newValue else {
                if oldValue != newValue { persistLayout() }
                return
            }
            let fixed = LayoutEngine.enforceNoOverlap(layout)
            beginLayoutTransition(to: fixed)
            persistLayout()
        }
    }

    // MARK: - Idle / ambient animation

    /// Background loop that periodically picks a random node and puffs it
    /// when the user is idle (no selection). One puff at a time, spaced
    /// 3.5–6.5 seconds apart. Sleeps quietly during user interaction.
    private func runAmbientCycle() async {
        // Small initial delay so the first puff doesn't fire while the
        // layout is still settling.
        try? await Task.sleep(for: .seconds(2))
        while !Task.isCancelled {
            let pause = Double.random(in: 3.5...6.5)
            try? await Task.sleep(for: .seconds(pause))
            if Task.isCancelled { break }

            // Only act when the user is idle and we have nodes to choose from.
            guard selectedNodeID == nil, !store.graph.nodes.isEmpty else { continue }

            // Pick a node, weighted toward higher-degree (more interesting)
            // nodes so the spotlight surfaces meaningful entries more often.
            let nodes = Array(store.graph.nodes.values)
            let chosen = pickWeightedNode(from: nodes) ?? nodes.randomElement()
            guard let id = chosen?.id, id != ambientHighlightID else { continue }

            ambientHighlightID = id
            ambientHighlightStart = Date().timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 86400)
        }
    }

    /// Generate a deterministic field of background specks once so they
    /// don't shimmer between redraws. Scattered across a wide world rect
    /// so panning reveals new specks rather than running out.
    private func seedAtmosphereSpecks() {
        guard atmosphereSpecks.isEmpty else { return }
        var rng = SplitMix64(seed: 0xC0FFEE_CAFE_BEEF)
        let count = 140
        let halfWidth: CGFloat = 4000
        let halfHeight: CGFloat = 3000
        atmosphereSpecks = (0..<count).map { _ in
            AtmosphereSpeck(
                x: CGFloat(rng.nextUnit() * 2 - 1) * halfWidth,
                y: CGFloat(rng.nextUnit() * 2 - 1) * halfHeight,
                radius: 0.6 + CGFloat(rng.nextUnit()) * 1.0,
                phase: rng.nextUnit() * 6.28318
            )
        }
    }

    /// Weighted random pick: prefer nodes with more connections.
    private func pickWeightedNode(from nodes: [Node]) -> Node? {
        let weights = nodes.map { 1 + (adjacency[$0.id]?.count ?? 0) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return nil }
        let target = Int.random(in: 0..<total)
        var running = 0
        for (i, w) in weights.enumerated() {
            running += w
            if running > target { return nodes[i] }
        }
        return nodes.last
    }

    // MARK: - Spatial node-creation handoff

    /// Pin the new node at its spawn world point (or near the current
    /// selection / origin if no point was provided), select it, animate
    /// a frame onto it, and clear the pending binding.
    private func consumePendingNewNode(_ pending: PendingNewNode) {
        let spawn: CGPoint = {
            if let p = pending.worldPoint { return p }
            // No explicit point — prefer "near the current selection"
            // so a `+` press without a long-press still feels spatial.
            // Fall back to the world origin if nothing's selected.
            if let sel = selectedNodeID, sel != pending.id,
               let p = effectivePosition(for: sel) {
                return CGPoint(x: p.x + 90, y: p.y + 30)
            }
            return .zero
        }()
        layout[pending.id] = spawn
        store.nodePositions[pending.id] = spawn
        selectedNodeID = pending.id
        persistLayout()
        // Defer the frame to the next runloop so the new node is in
        // `effectivePosition` before `frameHighlightedSubnet` reads it.
        Task { @MainActor in
            await Task.yield()
            frameHighlightedSubnet()
        }
        pendingNewNode = nil
    }

    // MARK: - Auto-framing

    /// Animate `scale` and `offset` so the currently highlighted set
    /// (selected node + 1-hop neighbors) fits the canvas with padding,
    /// with the selected node placed at the viewport center.
    /// Skipped if the layout or canvas size isn't ready yet.
    private func frameHighlightedSubnet() {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return }
        let highlighted = highlightedNodeIDs()
        let points = highlighted.compactMap { effectivePosition(for: $0) }
        guard !points.isEmpty else { return }

        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!
        let minY = ys.min()!, maxY = ys.max()!
        // Anchor the camera on the selected node so it lands dead-
        // center; fall back to bbox midpoint if (somehow) we don't
        // have a selection position.
        let centerWorld: CGPoint = {
            if let sel = selectedNodeID, let p = effectivePosition(for: sel) {
                return p
            }
            return CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        }()
        // Parallax factor of whichever node we're centering on. The
        // render projection is `sx = centre + p.x*scale + offset.x*pf`,
        // so to put `centerWorld` exactly at the canvas centre we need
        // `offset.x = -centerWorld.x * scale / pf`. Previously we
        // divided by 1.0 implicitly, which centered foreground nodes
        // (pf=1) correctly but left background-era selections drifting
        // off to the side — the "phantom centre" the user reported.
        let centerPF: CGFloat = {
            if let sel = selectedNodeID,
               let node = store.graph.nodes[sel] {
                let d = node.depth(in: store.config)
                return CGFloat(0.55 + 0.45 * d)
            }
            return 1.0
        }()
        // Symmetric extent around centerWorld — the largest distance
        // from center to any highlighted point, doubled. Ensures every
        // neighbor stays in-frame even though we're not bbox-centering.
        let halfWidthWorld  = max(centerWorld.x - minX, maxX - centerWorld.x)
        let halfHeightWorld = max(centerWorld.y - minY, maxY - centerWorld.y)
        // Floor the raw extent so a singleton (no neighbors) doesn't
        // try to zoom to infinity — but skip the old world-space +80
        // pad, which fought the scale-dependent label margin below.
        let widthWorld  = max(halfWidthWorld * 2, 1)
        let heightWorld = max(halfHeightWorld * 2, 1)

        // Screen-space margins. `chromePadding` keeps content out from
        // under the top bar / inspector; `labelMargin` is the bit that
        // was actually missing — label pills + node radii + idle puff
        // halos extend well past the bare node center, and without
        // this allowance the auto-fit was visually clipping at the
        // edges. The margin lives in screen space so it stays right
        // across zoom levels.
        let chromePadding: CGFloat = 60
        let labelMargin:   CGFloat = 80
        let inset = chromePadding + labelMargin
        let availableWidth  = max(canvasSize.width  - inset * 2, 200)
        let availableHeight = max(canvasSize.height - inset * 2, 200)

        let candidate = min(availableWidth / widthWorld,
                            availableHeight / heightWorld)
        // Don't zoom past 2.2× (a singleton would otherwise become huge),
        // and don't zoom out below the user's current setting unless we
        // need to.
        let targetScale = max(0.4, min(candidate, 2.2))

        let targetOffset = CGSize(
            width:  -centerWorld.x * targetScale / centerPF,
            height: -centerWorld.y * targetScale / centerPF
        )

        withAnimation(.easeInOut(duration: 0.55)) {
            scale = targetScale
            offset = targetOffset
            lastScaleValue = 1
        }
    }

    /// Animate scale + offset so every currently-visible node fits in
    /// the viewport with padding. Used by the top-bar Fit-to-view
    /// button and the auto-frame-on-load handler. When node counts are
    /// small, caps zoom at 2.2× so a cluster of three doesn't look
    /// like a wall of buttons.
    private func frameAllVisible() {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return }
        let visibleSet: Set<String>? = visibleNodeFilter.map { filter in
            Set(store.graph.nodes.values.filter(filter).map(\.id))
        }
        let candidateIDs: [String] = {
            if let visibleSet { return Array(visibleSet) }
            return Array(store.graph.nodes.keys)
        }()
        let points = candidateIDs.compactMap { effectivePosition(for: $0) }
        guard !points.isEmpty else { return }

        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!
        let minY = ys.min()!, maxY = ys.max()!
        let centerWorld = CGPoint(x: (minX + maxX) / 2,
                                  y: (minY + maxY) / 2)
        let widthWorld  = max(maxX - minX, 1)
        let heightWorld = max(maxY - minY, 1)

        // Screen-space margins. `chromePadding` keeps content from
        // tucking under the top bar / inspector; `labelMargin` is the
        // bit that fixes the "fit clips at the edges" complaint —
        // node labels + radii + halos extend past the bare node
        // center in screen space, and without this allowance the
        // bbox math centered the *positions* perfectly but left the
        // rendered content overflowing.
        let chromePadding: CGFloat = 80
        let labelMargin:   CGFloat = 80
        let inset = chromePadding + labelMargin
        let availableWidth  = max(canvasSize.width  - inset * 2, 200)
        let availableHeight = max(canvasSize.height - inset * 2, 200)

        let candidate = min(availableWidth / widthWorld,
                            availableHeight / heightWorld)
        // Frame-all gets the same generous floor as direct manipulation,
        // capped above at 2.2× so a sparse cluster doesn't fill the
        // viewport with a wall of nodes.
        let targetScale = max(minScale, min(candidate, 2.2))
        // No selection → use foreground-layer parallax (pf=1) for the
        // centre. Mixing depths means we can't perfectly centre every
        // node; the foreground assumption is what the user's eye
        // tracks most naturally.
        let targetOffset = CGSize(width: -centerWorld.x * targetScale,
                                  height: -centerWorld.y * targetScale)

        withAnimation(.easeInOut(duration: 0.55)) {
            scale = targetScale
            offset = targetOffset
            lastScaleValue = 1
        }
    }

    // MARK: - Label pill

    /// Draw a resolved text label inside a capsule pill so titles read
    /// over the gradient and over other nodes. Pill + text share a single
    /// shadow layer for a unified "card lifted off the canvas" feel.
    /// Paint a soft "lit from upper-left" radial highlight on top of
    /// a node's flat fill so the disc reads as a gently-3D object
    /// rather than a flat token. Single light source, applied
    /// uniformly across the canvas — gives the field a coherent
    /// "topographical map under one overhead light" feel.
    ///
    /// Applied only to foreground (in-highlight, ambient, selected)
    /// fills; dimmed background nodes stay flat per the design
    /// agreement, and hero-image discs own their own treatment.
    /// Costs one extra `fill` per affected node per frame on top of
    /// the base color fill — fine for typical atlases (~100 visible
    /// foreground nodes) but worth profiling on 500+.
    private func applyNodeHighlight(in context: inout GraphicsContext,
                                    rect: CGRect) {
        // Bright spot offset toward upper-left for the lit-from-above
        // read. Two stops layered: a tight bright highlight near the
        // top-left and a softer secondary blooming out to the disc's
        // edge. Tuned a touch hotter than the initial pass — the
        // original 0.28 / 0.55 endRadius reads as essentially flat
        // on saturated node colors.
        let inset = rect.width * 0.22
        let center = CGPoint(x: rect.midX - inset,
                             y: rect.midY - inset)
        let shading = GraphicsContext.Shading.radialGradient(
            Gradient(stops: [
                .init(color: .white.opacity(0.55), location: 0.0),
                .init(color: .white.opacity(0.18), location: 0.35),
                .init(color: .white.opacity(0.0),  location: 0.85),
            ]),
            center: center,
            startRadius: 0,
            endRadius: rect.width * 0.7
        )
        context.fill(Path(ellipseIn: rect), with: shading)
    }

    private func drawLabelPill(
        in context: GraphicsContext,
        text resolved: GraphicsContext.ResolvedText,
        at center: CGPoint,
        fill: Color,
        stroke: Color? = nil,
        shadow: (color: Color, radius: CGFloat, y: CGFloat)
    ) {
        let textSize = resolved.measure(in: CGSize(width: 600, height: 100))
        let padH: CGFloat = 6
        let padV: CGFloat = 2
        let pillRect = CGRect(
            x: center.x - textSize.width / 2 - padH,
            y: center.y - textSize.height / 2 - padV,
            width: textSize.width + padH * 2,
            height: textSize.height + padV * 2
        )
        let pillPath = Path(
            roundedRect: pillRect,
            cornerRadius: pillRect.height / 2
        )
        context.drawLayer { ctx in
            ctx.addFilter(.shadow(
                color: shadow.color,
                radius: shadow.radius,
                x: 0,
                y: shadow.y
            ))
            ctx.fill(pillPath, with: .color(fill))
            if let stroke {
                ctx.stroke(pillPath, with: .color(stroke), lineWidth: 1)
            }
            ctx.draw(resolved, at: center, anchor: .center)
        }
    }

    // MARK: - Layout pipeline (circular seed → background force-directed)

    private func rebuildLayoutPipeline() async {
        // Cancel any prior force-directed compute so its result gets
        // discarded by the isCancelled check below, rather than racing
        // the new layout into the canvas.
        layoutTask?.cancel()
        layoutTask = nil

        let snapshotNodes = Array(store.graph.nodes.values)
        let nodeIDs = snapshotNodes.map { $0.id }
        let edgePairs = store.graph.edges.map { ($0.sourceID, $0.targetID) }

        rebuildAdjacency()

        guard !nodeIDs.isEmpty else {
            layout = [:]
            store.nodePositions = [:]
            return
        }

        // Try to restore a saved layout for the same node set. If every
        // current node has a saved position we skip recomputation — the
        // user's persistent placements stay put across launches.
        if let persisted = LayoutPersistence.load(for: store.writableAtlasURL) {
            let saved = persisted.cgPositions
            if Set(nodeIDs).isSubset(of: Set(saved.keys)) {
                layout = saved
                scale = max(minScale, min(maxScale, CGFloat(persisted.scale)))
                offset = CGSize(width: persisted.offsetX, height: persisted.offsetY)
                layoutAlgorithm = persisted.algorithm ?? .forceDirected
                noOverlap = persisted.noOverlap ?? false
                if let d = persisted.highlightDepth {
                    highlightDepth = max(1, min(4, d))
                }
                if noOverlap {
                    layout = LayoutEngine.enforceNoOverlap(layout)
                }
                store.nodePositions = layout
                store.layoutSettleTick &+= 1
                return
            }
        }

        // 1. Cheap circular seed so something appears immediately.
        layout = makeCircularLayout(for: nodeIDs)
        store.nodePositions = layout
        layoutAlgorithm = .circular

        // 2. Background force-directed layout, swapped in once it converges.
        let solver = ForceDirectedLayout()
        let task = Task.detached(priority: .userInitiated) {
            solver.compute(nodeIDs: nodeIDs, edges: edgePairs)
        }
        layoutTask = task
        let computed = await task.value

        // Bail if a newer pipeline cancelled us, or the graph has been
        // replaced under us while we were thinking.
        guard !task.isCancelled,
              store.graph.nodes.count == nodeIDs.count else { return }

        let next = noOverlap
            ? LayoutEngine.enforceNoOverlap(computed)
            : computed
        beginLayoutTransition(to: next)
        layoutAlgorithm = .forceDirected
        persistLayout()
        store.layoutSettleTick &+= 1
    }

    /// Switch to a specific layout algorithm. Springs the positions
    /// across so the user keeps spatial memory through the transition.
    func applyLayout(_ algorithm: LayoutAlgorithm) async {
        let nodeIDs = Array(store.graph.nodes.keys)
        guard !nodeIDs.isEmpty else { return }
        let edgePairs = store.graph.edges.map { ($0.sourceID, $0.targetID) }

        let computed: [String: CGPoint]
        switch algorithm {
        case .forceDirected:
            layoutTask?.cancel()
            let solver = ForceDirectedLayout()
            let task = Task.detached(priority: .userInitiated) {
                solver.compute(nodeIDs: nodeIDs, edges: edgePairs)
            }
            layoutTask = task
            let result = await task.value
            guard !task.isCancelled else { return }
            computed = result
        case .circular:
            computed = makeCircularLayout(for: nodeIDs)
        case .grid:
            computed = LayoutEngine.grid(nodeIDs: nodeIDs)
        case .radial:
            computed = LayoutEngine.radial(
                nodeIDs: nodeIDs,
                adjacency: adjacency,
                root: selectedNodeID
            )
        case .hierarchical:
            computed = LayoutEngine.hierarchical(
                nodeIDs: nodeIDs,
                adjacency: adjacency,
                root: selectedNodeID
            )
        case .cluster:
            // Community detection (Label Propagation) groups nodes
            // into clusters; centroids on an outer ring, intra-
            // cluster FA2 settles members. Snapshot the graph here
            // (on the MainActor) so the background pass works on a
            // pure value.
            let graphSnapshot = store.graph
            computed = await Task.detached(priority: .userInitiated) {
                let partition = GraphAnalysis.communityPartition(of: graphSnapshot)
                return LayoutEngine.cluster(
                    nodeIDs: nodeIDs,
                    edges: edgePairs,
                    partition: partition
                )
            }.value
        case .timeline:
            // Era-weighted timeline — node era → column, members
            // distributed vertically. Nodes without an era land in
            // a "no era" column on the right.
            let allNodes = Array(store.graph.nodes.values)
            let eraTable: [String: Double] = store.config.eras.reduce(into: [:]) {
                $0[$1.name.lowercased()] = $1.weight
            }
            computed = LayoutEngine.timeline(
                nodes: allNodes,
                eraWeights: eraTable
            )
        }

        guard store.graph.nodes.count == nodeIDs.count else { return }
        var next = computed
        if noOverlap {
            next = LayoutEngine.enforceNoOverlap(next)
        }
        beginLayoutTransition(to: next)
        layoutAlgorithm = algorithm
        persistLayout()
    }

    /// Snapshot current layout + view state and persist to disk.
    private func persistLayout() {
        var snapshot = PersistedLayout()
        snapshot.positions = layout.mapValues(PersistedLayout.Point.init)
        snapshot.scale = Double(scale)
        snapshot.offsetX = Double(offset.width)
        snapshot.offsetY = Double(offset.height)
        snapshot.algorithm = layoutAlgorithm
        snapshot.noOverlap = noOverlap
        snapshot.highlightDepth = highlightDepth
        let atlasURL = store.writableAtlasURL
        Task.detached { LayoutPersistence.save(snapshot, for: atlasURL) }
    }

    private func makeCircularLayout(for ids: [String]) -> [String: CGPoint] {
        let count = max(ids.count, 1)
        let radius = CGFloat(280 + min(ids.count, 600) / 2)
        var new: [String: CGPoint] = [:]
        new.reserveCapacity(count)
        for (i, id) in ids.enumerated() {
            let angle = 2 * .pi * CGFloat(i) / CGFloat(count)
            new[id] = CGPoint(x: cos(angle) * radius, y: sin(angle) * radius)
        }
        return new
    }

    // MARK: - Highlight set (N-hop BFS from the selection)

    private func highlightedNodeIDs() -> Set<String> {
        guard let seed = selectedNodeID else { return [] }
        var visited: Set<String> = [seed]
        var frontier: [String] = [seed]
        for _ in 0..<highlightDepth {
            var next: [String] = []
            for node in frontier {
                for neighbor in adjacency[node] ?? [] where !visited.contains(neighbor) {
                    visited.insert(neighbor)
                    next.append(neighbor)
                }
            }
            if next.isEmpty { break }
            frontier = next
        }
        return visited
    }

    private func rebuildAdjacency() {
        var adj: [String: [String]] = [:]
        adj.reserveCapacity(store.graph.nodes.count)
        for edge in store.graph.edges {
            adj[edge.sourceID, default: []].append(edge.targetID)
            adj[edge.targetID, default: []].append(edge.sourceID)
        }
        adjacency = adj

        var depths: [String: Double] = [:]
        var desatColors: [String: Color] = [:]
        depths.reserveCapacity(store.graph.nodes.count)
        desatColors.reserveCapacity(store.graph.nodes.count)
        for node in store.graph.nodes.values {
            let d = node.depth(in: store.config)
            depths[node.id] = d
            let desat = CGFloat(1.0 - d) * 0.55
            desatColors[node.id] = nodeColor(node).desaturated(by: desat)
        }
        nodeDepths = depths
        nodeDesaturatedColor = desatColors

        depthOrderedNodes = store.graph.nodes.values
            .sorted { (depths[$0.id] ?? 0.55) < (depths[$1.id] ?? 0.55) }
    }

    // MARK: - Node sizing by degree

    // Wider dynamic range so densely-connected hubs visibly tower over
    // sparse leaves (the old 10–28 band read as near-uniform once the
    // sqrt curve compressed it). Floor lowered so leaves recede, ceiling
    // + factor raised so hubs dominate and graph structure stays legible
    // even zoomed out. Kept in lockstep with `GraphMetalView.nodeWorldRadius`.
    private let minNodeRadius: CGFloat = 5
    private let degreeRadiusFactor: CGFloat = 5.0   // multiplier on sqrt(degree)
    private let maxNodeRadius: CGFloat = 64

    private func radiusFor(nodeID: String) -> CGFloat {
        let degree = adjacency[nodeID]?.count ?? 0
        let base = minNodeRadius
            + degreeRadiusFactor * CGFloat(sqrt(Double(degree)))
        let clampedBase = min(base, maxNodeRadius)
        // Soft zoom-coupling so the canvas reads as a spatial field
        // rather than an abstract flat graph. sqrt() curve damps the
        // extremes; the clamp keeps the smallest details legible when
        // zoomed all the way out and prevents nodes from dominating
        // the canvas when zoomed all the way in. Hit-testing reuses
        // this value, so taps continue to land where the eye expects.
        let zoomFactor = min(1.9, max(0.55, sqrt(scale)))
        return clampedBase * zoomFactor
    }


    // MARK: - Hit testing

    private func handleTap(at point: CGPoint, size: CGSize) {
        // Connect mode intercepts taps before selection.
        if connectingFromID != nil {
            commitConnect(at: point, size: size)
            return
        }

        if let hit = nodeAt(screenPoint: point, size: size) {
            selectedNodeID = hit
            return
        }
        // Sticky-selection: if the tap landed within the halo of the
        // currently-selected node (its orbital-sparks ring + a touch
        // of slack), keep the selection rather than deselecting. The
        // visible idle animation tells the user "this is what's
        // focused" — a tap near the glow should reaffirm focus, not
        // throw it away.
        if let id = selectedNodeID,
           isTapInsideSelectionHalo(at: point, of: id, size: size) {
            return
        }
        selectedNodeID = nil
        // Pulse-start is driven by `.onChange(of: selectedNodeID)` so it
        // fires for selections coming from the inspector too.
    }

    /// Commit a Connect-mode action at `endPoint` — tap target,
    /// shift+drag release, etc. all route through this single
    /// helper.
    ///
    ///   • Hits a node and that node is the source → cancel.
    ///   • Hits any other node → `store.createEdge`, surfacing
    ///     the duplicate / error message via `loadStatus` but
    ///     leaving connect mode armed so the user can re-target.
    ///   • Hits empty canvas → invoke `onConnectDropEmpty` so the
    ///     host opens `AddNodeSheet` seeded with this source.
    private func commitConnect(at endPoint: CGPoint, size: CGSize) {
        guard let sourceID = connectingFromID else { return }
        if let target = nodeAt(screenPoint: endPoint, size: size) {
            if target == sourceID {
                connectingFromID = nil
                return
            }
            if let err = store.createEdge(from: sourceID, to: target) {
                store.loadStatus = err
                Haptics.tap(.medium)
                // Keep connect mode armed so the user can pick a
                // different target without re-entering the gesture.
                return
            }
            if let t = store.graph.nodes[target] {
                store.loadStatus = "Linked → \(t.label)"
            }
            Haptics.tap(.medium)
            connectingFromID = nil
            return
        }
        let world = worldPoint(at: endPoint, size: size)
        let cb = onConnectDropEmpty
        let sid = sourceID
        connectingFromID = nil
        cb?(sid, world)
    }

    /// Connect-mode rubber band overlay. Draws a gold line from the
    /// armed source to the currently-hovered candidate target — and
    /// a source-side glow ring so the user can see which node is
    /// armed even before they hover a target. Returns an empty view
    /// when not in connect mode or when positions aren't available.
    @ViewBuilder
    private func connectRubberBand(in size: CGSize) -> some View {
        if let sourceID = connectingFromID,
           let srcScreen = screenPosition(for: sourceID, size: size) {
            ZStack(alignment: .topLeading) {
                // Source-side halo so the user always sees the armed
                // node even with no hover target yet.
                Circle()
                    .stroke(selectionGold.opacity(0.55), lineWidth: 2)
                    .frame(width: 38, height: 38)
                    .position(srcScreen)

                if let targetID = hoveredNodeID,
                   targetID != sourceID,
                   let tgtScreen = screenPosition(for: targetID, size: size) {
                    Path { path in
                        path.move(to: srcScreen)
                        path.addLine(to: tgtScreen)
                    }
                    .stroke(selectionGold.opacity(0.75),
                            style: StrokeStyle(lineWidth: 2.5,
                                               lineCap: .round,
                                               dash: [6, 4]))
                    // Target-side ring on the hovered candidate
                    // matches the source halo so the relationship
                    // reads as A↔B before the user commits.
                    Circle()
                        .stroke(selectionGold.opacity(0.85), lineWidth: 2.5)
                        .frame(width: 42, height: 42)
                        .position(tgtScreen)
                }
            }
            .animation(.easeOut(duration: 0.15), value: hoveredNodeID)
        }
    }

    /// Screen-space center of `nodeID` for overlay drawing (Connect-
    /// mode rubber band, future affordances). Mirrors the projection
    /// the Canvas draw pass uses, sans the per-frame drift wobble.
    /// Returns `nil` when the node is hidden by a lens filter or
    /// otherwise lacks a layout entry.
    func screenPosition(for nodeID: String, size: CGSize) -> CGPoint? {
        guard let p = effectivePosition(for: nodeID),
              let node = store.graph.nodes[nodeID] else { return nil }
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let depth = node.depth(in: store.config)
        let pf = CGFloat(0.55 + 0.45 * depth)
        let sx = centre.x + p.x * scale + offset.width * pf
        let sy = centre.y + p.y * scale + offset.height * pf
        return CGPoint(x: sx, y: sy)
    }

    private func isTapInsideSelectionHalo(at screenPoint: CGPoint,
                                          of nodeID: String,
                                          size: CGSize) -> Bool {
        guard let p = effectivePosition(for: nodeID),
              let node = store.graph.nodes[nodeID] else { return false }
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let depth = node.depth(in: store.config)
        let pf = CGFloat(0.55 + 0.45 * depth)
        let sx = centre.x + p.x * scale + offset.width * pf
        let sy = centre.y + p.y * scale + offset.height * pf
        let d = hypot(sx - screenPoint.x, sy - screenPoint.y)
        let depthSizeMul: CGFloat = 0.85 + 0.35 * CGFloat(depth)
        // Visible halo: node radius + orbital-sparks ring (14 pt out in
        // screen space) + 8 pt of forgiveness. The orbital sparks are
        // the visual edge of the selection — taps inside that ring are
        // clearly aimed at the selection, not the empty canvas.
        let haloRadius = (radiusFor(nodeID: nodeID) * depthSizeMul) + 14 + 8
        return d < haloRadius
    }

    // MARK: - Edge batching

    private struct EdgeBatches {
        var dim: [EdgeStroke] = []
        var bright: [EdgeStroke] = []
    }

    /// Build the per-edge recipe list. Called once per (graph ×
    /// selection × highlight × lens) tuple — everything color- and
    /// depth-related lives here, only the screen positions need to
    /// be recomputed per frame.
    private func buildEdgeRecipes(highlight: Set<String>,
                                  hasSelection: Bool,
                                  visibleSet: Set<String>?) -> [EdgeStrokeRecipe] {
        var recipes: [EdgeStrokeRecipe] = []
        recipes.reserveCapacity(store.graph.edges.count)

        for edge in store.graph.edges {
            let sourceID = edge.sourceID
            let targetID = edge.targetID

            if let visibleSet,
               !(visibleSet.contains(sourceID) && visibleSet.contains(targetID)) {
                continue
            }
            guard let sourceNode = store.graph.nodes[sourceID],
                  let targetNode = store.graph.nodes[targetID] else { continue }
            // Also guard that both endpoints have a known layout
            // position — without that the per-frame loop would
            // have to skip them anyway.
            guard effectivePosition(for: sourceID) != nil,
                  effectivePosition(for: targetID) != nil else { continue }

            let dA = nodeDepths[sourceID] ?? 0.55
            let dB = nodeDepths[targetID] ?? 0.55
            let sourceInHighlight = !hasSelection || highlight.contains(sourceID)
            let targetInHighlight = !hasSelection || highlight.contains(targetID)
            let sourceOpacity = (sourceInHighlight ? 1.0 : dimOpacity)
                * (0.55 + 0.45 * dA)
            let targetOpacity = (targetInHighlight ? 1.0 : dimOpacity)
                * (0.55 + 0.45 * dB)
            let colorFrom = (nodeDesaturatedColor[sourceID] ?? nodeColor(sourceNode))
                .opacity(sourceOpacity)
            let colorTo = (nodeDesaturatedColor[targetID] ?? nodeColor(targetNode))
                .opacity(targetOpacity)
            let seed = abs(edge.id.hashValue)
            let isBright = !hasSelection ||
                (highlight.contains(sourceID) && highlight.contains(targetID))
            recipes.append(EdgeStrokeRecipe(
                sourceID: sourceID,
                targetID: targetID,
                dA: dA,
                dB: dB,
                colorFrom: colorFrom,
                colorTo: colorTo,
                curveSign: (seed & 1) == 0 ? 1 : -1,
                isBright: isBright
            ))
        }
        return recipes
    }

    /// Per-frame fast path: walk the precomputed recipes and resolve
    /// only the screen positions (which depend on the per-frame
    /// drift wobble). Splits bright/dim for Z-order.
    private func edgeBatches(from recipes: [EdgeStrokeRecipe],
                             toScreen: (String, CGPoint, Double) -> CGPoint) -> EdgeBatches {
        var batches = EdgeBatches()
        batches.dim.reserveCapacity(recipes.count / 4)
        batches.bright.reserveCapacity(recipes.count)
        for r in recipes {
            guard let a = effectivePosition(for: r.sourceID),
                  let b = effectivePosition(for: r.targetID) else { continue }
            let stroke = EdgeStroke(
                from: toScreen(r.sourceID, a, r.dA),
                to: toScreen(r.targetID, b, r.dB),
                colorFrom: r.colorFrom,
                colorTo: r.colorTo,
                curveSign: r.curveSign
            )
            if r.isBright {
                batches.bright.append(stroke)
            } else {
                batches.dim.append(stroke)
            }
        }
        return batches
    }

    /// Build the quadratic Bezier path for one edge. The control point
    /// is offset perpendicular to the line by a fraction of its length
    /// (so short edges curve subtly, long edges curve more), with the
    /// stable per-edge sign in `EdgeStroke.curveSign` choosing which
    /// side of the line the bend lands on.
    private func edgePath(_ stroke: EdgeStroke) -> Path {
        let dx = stroke.to.x - stroke.from.x
        let dy = stroke.to.y - stroke.from.y
        let length = max(sqrt(dx * dx + dy * dy), 1)
        // 12% of the line length keeps the curve readable without
        // overwhelming the layout.
        let bend = length * 0.12 * stroke.curveSign
        // Perpendicular unit vector → control point offset from midpoint.
        let perpX = -dy / length
        let perpY = dx / length
        let midX = (stroke.from.x + stroke.to.x) / 2
        let midY = (stroke.from.y + stroke.to.y) / 2
        let control = CGPoint(
            x: midX + perpX * bend,
            y: midY + perpY * bend
        )
        var path = Path()
        path.move(to: stroke.from)
        path.addQuadCurve(to: stroke.to, control: control)
        return path
    }

    // MARK: - Gestures

    private func pinchGesture() -> some Gesture {
        // `MagnifyGesture` (iOS 17 / macOS 14+) is the modern replacement
        // for `MagnificationGesture` — the older API still works but
        // touch-handling on iPad has been observed to lag behind it.
        MagnifyGesture()
            .onChanged { value in
                let delta = value.magnification / lastScaleValue
                let newScale = scale * delta
                scale = max(minScale, min(maxScale, newScale))
                lastScaleValue = value.magnification
            }
            .onEnded { _ in
                lastScaleValue = 1
            }
    }

    /// Drag gesture: if started on a node, drag that node; otherwise pan
    /// the canvas. On macOS, middle-mouse-drag also pans (via the
    /// MouseInputMonitor NSEvent layer) — both paths coexist. On iOS /
    /// iPadOS, this gesture is the only pan affordance.
    private func nodeDragGesture(size: CGSize) -> some Gesture {
        // `minimumDistance: 10` so the drag doesn't engage on finger
        // jitter during a long-press hold. The radial-menu LongPress
        // accepts up to 8pt of movement before cancelling; the drag
        // needs to require more than that or every long-press hold
        // turns into an accidental node drag (which moved the node
        // out from under the finger and dropped the radial trigger
        // into empty canvas instead of the intended node).
        //
        // Panning still feels responsive — a deliberate pan move
        // crosses 10pt almost instantly; a held finger doesn't.
        DragGesture(minimumDistance: 10, coordinateSpace: .local)
            .onChanged { value in
                // While Connect mode is armed (radial-initiated or
                // shift+drag in this same gesture), suppress node
                // drag / pan — the rubber-band overlay handles the
                // visual, and the commit fires on .onEnded below.
                if connectingFromID != nil { return }
                if draggingNodeID == nil && panAnchor == nil {
                    if let hit = nodeAt(screenPoint: value.startLocation, size: size) {
                        #if os(macOS)
                        // Shift+drag from a node arms Connect mode
                        // and skips the node drag — the macOS power-
                        // user accelerator for the spatial wire-up.
                        if NSEvent.modifierFlags.contains(.shift) {
                            connectingFromID = hit
                            selectedNodeID = hit
                            return
                        }
                        #endif
                        // Started on a node → drag that node.
                        draggingNodeID = hit
                        selectedNodeID = hit
                        nodeDragStartWorld = effectivePosition(for: hit)
                    } else {
                        // Empty canvas → start a pan.
                        panAnchor = offset
                    }
                }
                if let id = draggingNodeID, let start = nodeDragStartWorld {
                    // Translate by the drag delta in world coords. This
                    // is parallax-correct: the node's screen position
                    // changes by exactly `value.translation`, no jump.
                    // (Using `worldPoint(value.location)` would snap the
                    // node center to the touch, losing the depth
                    // parallax offset and producing the "jumps above
                    // the finger" feel.)
                    let dragged = CGPoint(
                        x: start.x + value.translation.width / scale,
                        y: start.y + value.translation.height / scale
                    )
                    layout[id] = dragged
                    store.nodePositions[id] = dragged
                } else if let anchor = panAnchor {
                    offset = CGSize(
                        width: anchor.width + value.translation.width,
                        height: anchor.height + value.translation.height
                    )
                }
            }
            .onEnded { value in
                // Connect mode commits at drop point — covers both
                // the shift+drag path (started this gesture) and the
                // radial-armed path (where the user happened to drag
                // rather than tap).
                if connectingFromID != nil {
                    commitConnect(at: value.location, size: size)
                    return
                }
                if draggingNodeID != nil {
                    draggingNodeID = nil
                    nodeDragStartWorld = nil
                    persistLayout()
                }
                panAnchor = nil
            }
    }

    /// World-space position the canvas should render for a given node.
    /// During an active `layoutTransition`, eases from the snapshotted
    /// `from` toward the target `to` based on wallclock time so the
    /// Canvas's per-frame reads sample a smooth interpolation rather
    /// than a teleport. Nodes present in only one side of the
    /// transition snap to whichever side they exist in.
    private func effectivePosition(for id: String) -> CGPoint? {
        if let tx = layoutTransition,
           let from = tx.from[id], let to = tx.to[id] {
            let elapsed = Date().timeIntervalSinceReferenceDate - tx.startTime
            if elapsed < tx.duration {
                let raw = max(0, min(1, elapsed / tx.duration))
                // easeOutQuart — fast settle without overshoot, so the
                // graph "lands" cleanly on big atlases where overshoot
                // looks like jitter.
                let alpha = 1 - pow(1 - raw, 4)
                return CGPoint(
                    x: from.x + (to.x - from.x) * alpha,
                    y: from.y + (to.y - from.y) * alpha
                )
            }
        }
        return layout[id]
    }

    /// Snapshot the current `layout` and animate every node toward
    /// `target` over `duration`. Replaces SwiftUI `withAnimation` for
    /// the layout dictionary — the Canvas reads positions imperatively
    /// per frame and can't see SwiftUI's view-tree interpolation.
    private func beginLayoutTransition(to target: [String: CGPoint],
                                       duration: TimeInterval = 0.8) {
        let start = Date().timeIntervalSinceReferenceDate
        layoutTransition = LayoutTransition(
            from: layout,
            to: target,
            startTime: start,
            duration: duration
        )
        layout = target
        store.nodePositions = target
        // Drop the transition once it's done so per-frame lookups
        // short-circuit to the cheap `layout[id]` path again.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration + 0.05))
            if layoutTransition?.startTime == start {
                layoutTransition = nil
            }
        }
    }

    /// Convert a screen-space point inside the canvas to a world-space
    /// coordinate, undoing the current scale/offset/centre transform.
    private func worldPoint(at screen: CGPoint, size: CGSize) -> CGPoint {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        return CGPoint(x: (screen.x - centre.x - offset.width) / scale,
                       y: (screen.y - centre.y - offset.height) / scale)
    }

    /// Hit-test a screen point and return the id of the topmost visible
    /// node under the cursor (respecting per-node radius + zoom-aware
    /// slack + the depth-based parallax offset).
    private func nodeAt(screenPoint: CGPoint, size: CGSize) -> String? {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let slack: CGFloat = 4
        let visibleSet: Set<String>? = visibleNodeFilter.map { filter in
            Set(store.graph.nodes.values.filter(filter).map(\.id))
        }
        // When a node is selected, dimmed nodes outside the N-hop
        // highlight neighborhood are visually receding and should
        // not be tappable — taps in their region fall through to
        // "empty canvas" so the user can deselect. EXCEPTION: while
        // Connect mode is armed, every node is a valid target,
        // including dimmed / distant ones, otherwise far edges can't
        // be drawn without first clearing the selection.
        let highlightFilter: Set<String>? = {
            if connectingFromID != nil { return nil }
            guard selectedNodeID != nil else { return nil }
            return highlightedNodeIDs()
        }()
        // Walk strictly front-to-back. The first node whose visual
        // disk OR label pill contains the tap wins — even if a
        // backgrounded node happens to sit closer to the tap point,
        // the foreground node is what the user can actually see on
        // top. This matches the rendering Z-order and prevents
        // accidental selection of faded background nodes "behind"
        // foreground ones the eye is on.
        for node in depthOrderedNodes.reversed() {
            let id = node.id
            if let visibleSet, !visibleSet.contains(id) { continue }
            if let highlightFilter, !highlightFilter.contains(id) { continue }
            guard let p = effectivePosition(for: id) else { continue }
            let depth = node.depth(in: store.config)
            let pf = CGFloat(0.55 + 0.45 * depth)
            // Same projection as toScreen, minus the per-frame drift
            // (drift wobble shouldn't disturb hit-testing).
            let sx = centre.x + p.x * scale + offset.width * pf
            let sy = centre.y + p.y * scale + offset.height * pf
            let d = hypot(sx - screenPoint.x, sy - screenPoint.y)
            // Hit radius mirrors the rendered visual radius: nodes
            // shrink with depth via `depthSizeMul = 0.85 + 0.35·depth`
            // in the draw pass, so the hit area follows.
            let depthSizeMul: CGFloat = 0.85 + 0.35 * CGFloat(depth)
            let tapRadius = (radiusFor(nodeID: id) * depthSizeMul) + slack
            if d < tapRadius {
                return id
            }
            // Label pill: a node's drawn label can extend well past
            // the disc — taps on the visible text should hit the
            // node even when the disc itself is far smaller. The
            // pill is centered ON the node center (see `drawLabelPill`
            // in the render pass), sized to the label text.
            if estimatedLabelRect(for: node,
                                  centeredAt: CGPoint(x: sx, y: sy))
                .contains(screenPoint) {
                return id
            }
        }
        return nil
    }

    /// Conservative bounding rect for a node's drawn label pill,
    /// centered on the node's screen position. Used to expand the
    /// hit area beyond the visible disc — the label is what the
    /// user sees and aims at, so it should be tappable.
    ///
    /// Uses a coarse glyph-width estimate rather than calling out to
    /// `NSString.size(withAttributes:)` per node per tap: a single
    /// tap can hit-test the whole node set, and a synchronous AppKit
    /// text measurement on every iteration was unacceptable. The
    /// estimate is generous (slightly oversized) so the user is
    /// rewarded for tapping anywhere near the visible label, even
    /// if it overshoots by a few points horizontally.
    private func estimatedLabelRect(for node: Node,
                                    centeredAt center: CGPoint) -> CGRect {
        // The render pass uses sizes 10 (background) through ~14
        // (selected, pulsed). Pick the upper end so we don't miss
        // legitimate label taps when the node is selected and
        // breathing.
        let estFontSize: CGFloat = 12
        let glyphW: CGFloat = estFontSize * 0.62
        let textWidth = CGFloat(node.label.count) * glyphW
        let textHeight = estFontSize * 1.25
        let padH: CGFloat = 8
        let padV: CGFloat = 6
        return CGRect(
            x: center.x - textWidth / 2 - padH,
            y: center.y - textHeight / 2 - padV,
            width: textWidth + padH * 2,
            height: textHeight + padV * 2
        )
    }

    // MARK: - Styling

    private func nodeColor(_ node: Node) -> Color {
        if let spec = store.config.typeSpec(named: node.type) {
            return spec.color
        }
        return .white.opacity(0.9)
    }

    // MARK: - Hero image loading

    /// Fire-and-forget background load of a node's hero image. Resolves
    /// the filename relative to the node's directory, falls back to a
    /// atlas-wide search. Caches the result in `heroImages` so the
    /// Canvas can draw it next frame.
    private func triggerHeroLoad(for node: Node) {
        guard let hero = node.attributes["hero"], !hero.isEmpty,
              let path = node.filePath else { return }
        heroLoadInFlight.insert(node.id)
        let nodeID = node.id
        let nodeDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let atlas = store.writableAtlasURL
        Task.detached(priority: .utility) {
            let image = await HeroImageLoader.load(named: hero, near: nodeDir, atlas: atlas)
            await MainActor.run {
                if let image { heroImages[nodeID] = image }
                heroLoadInFlight.remove(nodeID)
            }
        }
    }

    // MARK: - Context menu (operates on currently selected node)

    @ViewBuilder
    private func selectedNodeMenu() -> some View {
        if let node = selectedNodeID.flatMap({ store.graph.nodes[$0] }) {
            Text(node.label)
            Button("Open note") { openSelectedNote(node) }
                .disabled(noteURL(for: node) == nil)
            Divider()
            Button("Clear selection") { selectedNodeID = nil }
        } else {
            Text("No node selected")
        }
    }

    /// Resolve the URL for a node's backing markdown file. `AtlasLoader` sets
    /// `filePath` to an absolute path on disk — prefer that over the
    /// bundle-based lookup in `Node+File.swift`, which never resolves because
    /// we don't ship the atlas as a bundle resource.
    private func noteURL(for node: Node) -> URL? {
        if let path = node.filePath { return URL(fileURLWithPath: path) }
        return node.file
    }

    private func openSelectedNote(_ node: Node) {
        if let url = noteURL(for: node) {
            _ = openFileURL(url)
        }
    }
}

// MARK: - Deterministic RNG for the atmosphere speck field

/// Tiny seeded RNG so the background star-field is identical every launch.
/// Not cryptographically anything — just stable + cheap.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    /// Returns a Double in `[0, 1)`.
    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

// MARK: - Mouse input monitor (macOS) — scroll wheel + middle-mouse drag

/// Invisible NSView that installs window-scoped `NSEvent` monitors for the
/// scroll wheel and middle-mouse drag. Returns `nil` from `hitTest(_:)` so
/// left-click events still reach SwiftUI underneath.
#if os(macOS)
struct MouseInputMonitor: NSViewRepresentable {
    var onScroll: ((CGFloat) -> Void)? = nil
    var onScrollAt: ((CGFloat, CGPoint) -> Void)? = nil
    let onMiddleDrag: (CGFloat, CGFloat) -> Void
    var onMiddleDragEnd: (() -> Void)? = nil

    func makeNSView(context: Context) -> NSView {
        let view = MouseInputView()
        view.onScroll = onScroll
        view.onScrollAt = onScrollAt
        view.onMiddleDrag = onMiddleDrag
        view.onMiddleDragEnd = onMiddleDragEnd
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? MouseInputView else { return }
        view.onScroll = onScroll
        view.onScrollAt = onScrollAt
        view.onMiddleDrag = onMiddleDrag
        view.onMiddleDragEnd = onMiddleDragEnd
    }

    private final class MouseInputView: NSView {
        var onScroll: ((CGFloat) -> Void)?
        var onScrollAt: ((CGFloat, CGPoint) -> Void)?
        var onMiddleDrag: ((CGFloat, CGFloat) -> Void)?
        var onMiddleDragEnd: (() -> Void)?
        private var monitor: Any?
        private var lastDragLocation: NSPoint?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil, let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                let mask: NSEvent.EventTypeMask = [
                    .scrollWheel,
                    .otherMouseDown, .otherMouseDragged, .otherMouseUp
                ]
                monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                    guard let self,
                          let window = self.window,
                          event.window === window else { return event }
                    let pt = self.convert(event.locationInWindow, from: nil)
                    let inside = self.bounds.contains(pt)

                    switch event.type {
                    case .scrollWheel:
                        guard inside else { return event }
                        let dy = event.hasPreciseScrollingDeltas
                            ? event.scrollingDeltaY
                            : event.scrollingDeltaY * 10
                        if let onScrollAt = self.onScrollAt {
                            // Convert AppKit bottom-left coordinates to SwiftUI top-left.
                            let topLeft = CGPoint(x: pt.x, y: self.bounds.height - pt.y)
                            onScrollAt(dy, topLeft)
                        } else {
                            self.onScroll?(dy)
                        }
                        return nil

                    case .otherMouseDown:
                        guard inside else { return event }
                        self.lastDragLocation = event.locationInWindow
                        return nil

                    case .otherMouseDragged:
                        guard let last = self.lastDragLocation else { return event }
                        let dx = event.locationInWindow.x - last.x
                        let dyWindow = event.locationInWindow.y - last.y
                        // NSWindow has y-up coords; SwiftUI offset uses y-down.
                        self.onMiddleDrag?(dx, -dyWindow)
                        self.lastDragLocation = event.locationInWindow
                        return nil

                    case .otherMouseUp:
                        guard self.lastDragLocation != nil else { return event }
                        self.lastDragLocation = nil
                        self.onMiddleDragEnd?()
                        return nil

                    default:
                        return event
                    }
                }
            } else if window == nil, let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#else
struct MouseInputMonitor: View {
    var onScroll: ((CGFloat) -> Void)? = nil
    var onScrollAt: ((CGFloat, CGPoint) -> Void)? = nil
    let onMiddleDrag: (CGFloat, CGFloat) -> Void
    var onMiddleDragEnd: (() -> Void)? = nil
    var body: some View {
        // Explicitly opt out of hit-testing so we never steal a touch
        // from the canvas's pinch / drag / tap gestures on iOS.
        Color.clear.allowsHitTesting(false)
    }
}
#endif

// MARK: - Saturation helper

fileprivate extension Color {
    /// Returns a copy of this color with its saturation reduced by
    /// `amount` (0 = unchanged, 1 = fully desaturated to gray). Used by
    /// the depth-axis renderer to "wash out" background nodes so older
    /// eras read as memory rather than just dim.
    func desaturated(by amount: CGFloat) -> Color {
        guard amount > 0 else { return self }
        let clamped = max(0, min(1, amount))
        #if canImport(UIKit)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getHue(&h, saturation: &s, brightness: &b, alpha: &a) else {
            return self
        }
        return Color(hue: h, saturation: s * (1 - clamped), brightness: b, opacity: a)
        #elseif canImport(AppKit)
        let nsColor = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        nsColor.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: h, saturation: s * (1 - clamped), brightness: b, opacity: a)
        #else
        return self
        #endif
    }
}
