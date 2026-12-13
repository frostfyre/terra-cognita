import SwiftUI
import MetalKit

#if canImport(AppKit)
import AppKit
typealias _ViewRepresentable = NSViewRepresentable
#endif
#if canImport(UIKit)
import UIKit
typealias _ViewRepresentable = UIViewRepresentable
#endif

/// High-speed Metal graph canvas host. Bulk geometry (atmosphere
/// specks, GPU-evaluated curved Bézier edges, foreground drop shadows,
/// and lit node discs) renders in instanced Metal draw calls via
/// `GraphRenderer`, while halos, hover rings, bridge rings, ambient
/// puffs, and labels render in a single consolidated `Canvas` overlay
/// (`GraphEffectsOverlay`) with adaptive ProMotion cadence.
struct GraphMetalView: View {
    @ObservedObject var store: GraphStore
    @Binding var selectedNodeID: String?
    @Binding var pendingNewNode: PendingNewNode?
    var visibleNodeFilter: ((Node) -> Bool)? = nil
    var filterRevision: Int = 0
    var onLongPressEmptyWorld: ((_ worldPoint: CGPoint, _ screenPoint: CGPoint) -> Void)?
    var onLongPressNode: ((_ nodeID: String, _ screenPoint: CGPoint) -> Void)?
    @Binding var frameAllPulse: Int
    @Binding var layoutAlgorithm: LayoutAlgorithm?
    @Binding var noOverlap: Bool
    @Binding var layoutRequest: LayoutAlgorithm?
    @Binding var highlightDepth: Int
    @Binding var connectingFromID: String?
    var onConnectDropEmpty: ((_ sourceID: String, _ worldPoint: CGPoint) -> Void)?
    var bridgeNodeIDs: Set<String> = []
    var duoPosture: DuoPosture = .unavailable
    var isObscured: Bool = false
    var onMetalUnavailable: (() -> Void)? = nil

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - Camera / input state

    @State private var camera = GraphRenderer.Camera()
    @State private var lastPanTranslation: CGSize = .zero
    @State private var lastMagnification: CGFloat = 1
    private let minCameraScale: CGFloat = 0.002
    private let maxCameraScale: CGFloat = 8.0
    @State private var hoveredNodeID: String?
    @State private var lastHoverPoint: CGPoint = .zero
    @State private var draggingNodeID: String?
    @State private var nodeDragStartWorld: CGPoint?
    @State private var isPanningCanvas = false
    @State private var isPinchingCanvas = false
    @State private var isScrollingCanvas = false
    @State private var scrollSettleTask: Task<Void, Never>?
    @State private var isCameraAnimating = false
    @State private var isLayoutAnimating = false
    @State private var isResizingViewport = false
    @State private var settledViewportSize: CGSize = .zero
    @State private var lastDuoGeo: DuoLayoutGeometry = .none
    @State private var resizeSettleTask: Task<Void, Never>?
    @State private var cameraAnimTask: Task<Void, Never>?
    @State private var layoutAnimTask: Task<Void, Never>?
    @State private var layoutComputeTask: Task<[String: CGPoint], Never>?
    /// Final destination positions while `animatePositions` is in flight so
    /// `frameAllVisible` / `frameHighlightedSubnet` frame the settled graph
    /// rather than an intermediate circular seed frame.
    @State private var targetLayoutPositions: [String: CGPoint]? = nil
    @State private var selectionPulseStart: TimeInterval?

    // MARK: - Precomputed graph & render caches

    @State private var adjacency: [String: [String]] = [:]
    @State private var nodeDepths: [String: Double] = [:]
    @State private var nodeSeeds: [String: Float] = [:]
    @State private var nodeRadii: [String: CGFloat] = [:]
    @State private var typeColors: [String: Color] = [:]
    @State private var typeRGBA: [String: (Float, Float, Float, Float)] = [:]
    @State private var depthOrderedNodes: [Node] = []
    @State private var highlightSet: Set<String> = []
    /// Prefix-sum degree-weighted table for O(log N) zero-allocation
    /// ambient puff selection (eliminates periodic 15K-node array copies).
    @State private var ambientWeightedPool: [(id: String, cumulative: Int)] = []

    /// Reference-type GPU & overlay backing store so SwiftUI diffs
    /// pointers + integer revisions in O(1) on every pan/zoom/resize.
    @StateObject private var renderData = GraphRenderData()
    @State private var nodeRenderIndex: [String: Int] = [:]
    @State private var edgeEndpoints: [(sourceID: String, targetID: String)] = []
    @State private var incidentEdgesByNode: [String: [(edgeIndex: Int, isSource: Bool)]] = [:]
    @State private var labelIndexByID: [String: Int] = [:]
    @State private var allLabelIndexByID: [String: Int] = [:]
    @State private var hitTestIndexByID: [String: Int] = [:]
    @State private var connectHitTestIndexByID: [String: Int] = [:]
    @State private var dataRevision: Int = 0
    @State private var highlightRevision: Int = 0
    @State private var overlayRevision: Int = 0
    @State private var speckRevision: Int = 0

    // MARK: - Ambient idle animation

    @State private var ambientHighlightID: String?
    @State private var ambientHighlightStart: TimeInterval?

    /// Coordinator handle for instant camera sync during resize.
    @StateObject private var bridge = MetalBridge()

    private static let selectionGold = JewelPalette.citrine
    private static let defaultNodeColor: (Float, Float, Float, Float) = (0.84, 0.87, 0.93, 1.0)

    /// True while any gesture, camera tween, layout transition, or
    /// window/screen resize warrants full ProMotion 120 fps refresh.
    private var isInteracting: Bool {
        isPanningCanvas
            || isPinchingCanvas
            || isScrollingCanvas
            || draggingNodeID != nil
            || isCameraAnimating
            || isLayoutAnimating
            || isResizingViewport
    }

    private var isRenderPaused: Bool {
        isObscured || scenePhase != .active
    }

    var body: some View {
        GeometryReader { geo in
            let projection = GraphProjection(camera: camera, viewSize: geo.size)
            let duoGeo = DuoLayoutGeometry.capture(from: geo, posture: duoPosture)

            ZStack {
                if bridge.rendererFailed {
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
                }

                MetalContainer(bridge: bridge,
                               renderData: renderData,
                               camera: camera,
                               dataRevision: dataRevision,
                               highlightRevision: highlightRevision,
                               speckRevision: speckRevision,
                               isInteractive: isInteracting,
                               isPaused: isRenderPaused,
                               reduceMotion: reduceMotion)

                GraphHeroImagesOverlay(renderData: renderData,
                                       dataRevision: overlayRevision,
                                       writableAtlasURL: store.writableAtlasURL,
                                       projection: projection,
                                       isInteractive: isInteracting,
                                       isPaused: isRenderPaused,
                                       reduceMotion: reduceMotion)

                GraphEffectsOverlay(
                    renderData: renderData,
                    dataRevision: overlayRevision,
                    selectedSnapshot: focusSnapshot(for: selectedNodeID),
                    selectionPulseStart: selectionPulseStart,
                    hoveredSnapshot: focusSnapshot(for: hoveredNodeID),
                    ambientSnapshot: selectedNodeID == nil ? focusSnapshot(for: ambientHighlightID) : nil,
                    ambientStart: ambientHighlightStart,
                    projection: projection,
                    isInteractive: isInteracting,
                    isPaused: isRenderPaused,
                    reduceMotion: reduceMotion
                )

                inputOverlay(geo: geo, duoGeo: duoGeo)

                if bridge.rendererFailed {
                    rendererFailureOverlay
                }
            }
            .overlay(alignment: .topLeading) {
                connectRubberBand(projection: projection)
                    .allowsHitTesting(false)
            }
            .onAppear {
                settledViewportSize = geo.size
                lastDuoGeo = duoGeo
                seedAtmosphereSpecks()
            }
            // Smoothly adapt across window resizes, fullscreen toggles,
            // display switches, and iPhone Duo fold ↔ unfold transitions.
            .onChange(of: geo.size) { _, newSize in
                lastDuoGeo = duoGeo
                handleViewportSizeChange(to: newSize)
            }
            .onChange(of: duoGeo) { _, newDuoGeo in
                lastDuoGeo = newDuoGeo
            }
            .onChange(of: bridge.rendererFailed) { _, failed in
                if failed { onMetalUnavailable?() }
            }
            // Trigger layout whenever a new atlas finishes loading OR on
            // initial mount (even when switching to a folder with the
            // exact same node count as the previous atlas).
            .task(id: store.loadCompletedTick) {
                await runLayoutPipeline()
            }
            .onChange(of: store.renderRevision) { _, _ in
                rebuildGraphCaches()
                rebuildRenderables()
            }
            .onChange(of: filterRevision) { _, _ in
                rebuildRenderables()
            }
            .onChange(of: bridgeNodeIDs) { _, _ in
                rebuildBridgeSnapshots()
                overlayRevision &+= 1
            }
            .onChange(of: selectedNodeID) { _, newValue in
                updateSelectionHighlight()
                if newValue != nil {
                    selectionPulseStart = GraphDrift.now()
                    frameHighlightedSubnet(size: geo.size, duoGeo: duoGeo)
                    ambientHighlightID = nil
                    ambientHighlightStart = nil
                    Haptics.tap(.light)
                } else {
                    selectionPulseStart = nil
                }
            }
            .onChange(of: highlightDepth) { _, _ in
                updateSelectionHighlight()
            }
            .onChange(of: frameAllPulse) { _, _ in
                if selectedNodeID != nil {
                    frameHighlightedSubnet(size: geo.size, duoGeo: duoGeo)
                } else {
                    frameAllVisible(size: geo.size, duoGeo: duoGeo)
                }
            }
            .onChange(of: layoutRequest) { _, newValue in
                guard let algorithm = newValue else { return }
                Task { @MainActor in
                    await applyLayout(algorithm)
                    layoutRequest = nil
                }
            }
            .onChange(of: noOverlap) { oldValue, newValue in
                guard oldValue != newValue, newValue else {
                    if oldValue != newValue { persistLayout() }
                    return
                }
                let snapshot = store.nodePositions
                let expectedCount = store.graph.nodes.count
                Task { @MainActor in
                    let fixed = await Task.detached(priority: .userInitiated) {
                        LayoutEngine.enforceNoOverlap(snapshot)
                    }.value
                    guard store.graph.nodes.count == expectedCount else { return }
                    animatePositions(to: fixed)
                    persistLayout(positions: fixed)
                }
            }
            .onChange(of: pendingNewNode) { _, newValue in
                guard let pending = newValue else { return }
                consumePendingNewNode(pending, size: geo.size, duoGeo: duoGeo)
            }
            .onChange(of: duoPosture) { oldPosture, newPosture in
                guard oldPosture != newPosture else { return }
                if selectedNodeID != nil && newPosture.isPartiallyFolded {
                    frameHighlightedSubnet(size: geo.size, duoGeo: duoGeo)
                }
            }
            .task { await runAmbientCycle() }
        }
    }

    // MARK: - Smooth window / screen-size transitions

    private func handleViewportSizeChange(to newSize: CGSize) {
        guard newSize.width >= 100, newSize.height >= 100 else { return }

        // First real layout measurement — record baseline without moving camera.
        if settledViewportSize.width < 100 || settledViewportSize.height < 100 {
            settledViewportSize = newSize
            return
        }

        // Boost Metal + overlay cadence to 120 fps while resizing so
        // discs and labels stay locked frame-for-frame with ZERO jitter.
        // We intentionally do NOT snap `camera` on every intermediate
        // frame of a live drag or fullscreen animation.
        isResizingViewport = true
        bridge.renderer?.setInteractionActive(true)

        let baseline = settledViewportSize
        resizeSettleTask?.cancel()
        resizeSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            isResizingViewport = false
            settledViewportSize = newSize

            // Only smoothly ease the camera after a genuine screen-size
            // transition (fullscreen ↔ windowed, moving across monitors,
            // or iPhone Duo fold ↔ unfold where the smaller dimension
            // changed by > 22%) — never zoom-jerk when opening/closing
            // the inspector sidebar.
            let oldMin = min(baseline.width, baseline.height)
            let newMin = min(newSize.width, newSize.height)
            let minRatio = newMin / max(oldMin, 1)
            guard !isCameraAnimating,
                  abs(minRatio - 1.0) > 0.22 else { return }

            let scaled = GraphProjection.scaledCamera(
                camera,
                from: baseline,
                to: newSize,
                minScale: minCameraScale,
                maxScale: maxCameraScale
            )
            if scaled != camera {
                animateCamera(to: scaled, duration: 0.35)
            }
        }
    }

    // MARK: - Snapshot & cache construction

    private func focusSnapshot(for id: String?) -> OverlayFocusSnapshot? {
        guard let id,
              let node = store.graph.nodes[id],
              let world = store.nodePositions[id] else { return nil }
        return OverlayFocusSnapshot(
            id: id,
            label: node.label,
            world: world,
            depth: nodeDepths[id] ?? 0.55,
            worldRadius: nodeRadii[id] ?? 10,
            seed: nodeSeeds[id] ?? Self.hashSeed(for: id),
            fillColor: typeColors[node.type ?? ""] ?? .white.opacity(0.9)
        )
    }

    private func rebuildRenderables() {
        cancelActiveMorph()
        let visibleSet: Set<String>? = visibleNodeFilter.map { filter in
            Set(store.graph.nodes.values.filter(filter).map(\.id))
        }
        buildNodeRenderablesAndOverlays(visibleSet: visibleSet)
        buildEdgeRenderables(visibleSet: visibleSet)
        dataRevision &+= 1
        updateSelectionHighlight()
    }

    /// Fast-path selection update: uploads ONLY a 1-byte-per-node highlight
    /// flag array to the GPU (50 KB for 50K nodes) and slices overlays/hit-test
    /// tables in O(|highlight|), completely avoiding O(N + E) geometry rebuilds
    /// when tapping nodes in large atlases.
    private func updateSelectionHighlight() {
        highlightSet = highlightedNodeIDs()
        guard let selID = selectedNodeID else {
            renderData.isHighlightActive = false
            renderData.highlightFlags = []
            renderData.labelCandidates = renderData.allLabelCandidates
            labelIndexByID = allLabelIndexByID
            renderData.hitTestEntries = renderData.connectHitTestEntries
            hitTestIndexByID = connectHitTestIndexByID
            renderData.hitTestGrid = renderData.connectHitTestGrid
            highlightRevision &+= 1
            overlayRevision &+= 1
            return
        }

        // 1. Compact 1-byte-per-node highlight mask for the GPU vertex shaders.
        var flags = [UInt8](repeating: 0, count: renderData.nodes.count)
        for id in highlightSet {
            if let idx = nodeRenderIndex[id], idx < flags.count {
                flags[idx] = 1
            }
        }
        renderData.highlightFlags = flags
        renderData.isHighlightActive = true

        // 2. O(|highlight|) label candidates — selected node first, then highest degree.
        var activeLabels: [OverlayNodeSnapshot] = []
        activeLabels.reserveCapacity(highlightSet.count)
        for id in highlightSet {
            if let allIdx = allLabelIndexByID[id], allIdx < renderData.allLabelCandidates.count {
                let base = renderData.allLabelCandidates[allIdx]
                activeLabels.append(OverlayNodeSnapshot(
                    id: base.id,
                    label: base.label,
                    world: base.world,
                    depth: base.depth,
                    seed: base.seed,
                    opacity: base.opacity,
                    isSelected: base.id == selID
                ))
            }
        }
        activeLabels.sort { a, b in
            if a.isSelected != b.isSelected { return a.isSelected }
            let degA = adjacency[a.id]?.count ?? 0
            let degB = adjacency[b.id]?.count ?? 0
            return degA > degB
        }
        var lIndex: [String: Int] = [:]
        lIndex.reserveCapacity(activeLabels.count)
        for (i, item) in activeLabels.enumerated() {
            lIndex[item.id] = i
        }
        renderData.labelCandidates = activeLabels
        labelIndexByID = lIndex

        // 3. O(|highlight|) front-to-back hit-test table + spatial grid.
        var activeHits: [(order: Int, entry: HitTestEntry)] = []
        activeHits.reserveCapacity(highlightSet.count)
        for id in highlightSet {
            if let cIdx = connectHitTestIndexByID[id], cIdx < renderData.connectHitTestEntries.count {
                activeHits.append((cIdx, renderData.connectHitTestEntries[cIdx]))
            }
        }
        activeHits.sort { $0.order < $1.order }
        let hitEntries = activeHits.map(\.entry)
        var htIdx: [String: Int] = [:]
        htIdx.reserveCapacity(hitEntries.count)
        for (i, e) in hitEntries.enumerated() { htIdx[e.id] = i }

        renderData.hitTestEntries = hitEntries
        hitTestIndexByID = htIdx
        renderData.hitTestGrid.rebuild(from: hitEntries)

        highlightRevision &+= 1
        overlayRevision &+= 1
    }

    private func cancelActiveMorph() {
        layoutAnimTask?.cancel()
        layoutAnimTask = nil
        isLayoutAnimating = false
        targetLayoutPositions = nil
        renderData.activeMorph = nil
        bridge.renderer?.cancelLayoutMorph()
    }

    private func rebuildBridgeSnapshots() {
        guard !bridgeNodeIDs.isEmpty else {
            renderData.bridgeSnapshots = []
            return
        }
        var out: [OverlayBridgeSnapshot] = []
        out.reserveCapacity(bridgeNodeIDs.count)
        for id in bridgeNodeIDs {
            guard let node = store.graph.nodes[id],
                  let world = store.nodePositions[id] else { continue }
            if let filter = visibleNodeFilter, !filter(node) { continue }
            out.append(OverlayBridgeSnapshot(
                id: id,
                world: world,
                depth: nodeDepths[id] ?? 0.55,
                worldRadius: nodeRadii[id] ?? 10,
                seed: nodeSeeds[id] ?? Self.hashSeed(for: id)
            ))
        }
        renderData.bridgeSnapshots = out
    }

    private func rebuildGraphCaches() {
        let nodeCount = store.graph.nodes.count
        var adj: [String: [String]] = [:]
        adj.reserveCapacity(nodeCount)
        for edge in store.graph.edges {
            adj[edge.sourceID, default: []].append(edge.targetID)
            adj[edge.targetID, default: []].append(edge.sourceID)
        }
        adjacency = adj

        var colors: [String: Color] = [:]
        var rgba: [String: (Float, Float, Float, Float)] = [:]
        colors.reserveCapacity(store.config.types.count)
        rgba.reserveCapacity(store.config.types.count)
        for spec in store.config.types {
            colors[spec.name] = spec.color
            rgba[spec.name] = GraphStore.rgba(of: spec.color)
        }
        typeColors = colors
        typeRGBA = rgba

        var depths: [String: Double] = [:]
        var seeds: [String: Float] = [:]
        var radii: [String: CGFloat] = [:]
        var weighted: [(id: String, cumulative: Int)] = []
        depths.reserveCapacity(nodeCount)
        seeds.reserveCapacity(nodeCount)
        radii.reserveCapacity(nodeCount)
        weighted.reserveCapacity(nodeCount)

        var runningWeight = 0
        for node in store.graph.nodes.values {
            depths[node.id] = node.depth(in: store.config)
            seeds[node.id] = Self.hashSeed(for: node.id)
            let degree = adj[node.id]?.count ?? 0
            radii[node.id] = GraphStore.nodeRadius(forDegree: degree)
            runningWeight += 1 + degree
            weighted.append((id: node.id, cumulative: runningWeight))
        }
        nodeDepths = depths
        nodeSeeds = seeds
        nodeRadii = radii
        ambientWeightedPool = weighted

        depthOrderedNodes = store.graph.nodes.values.sorted {
            (depths[$0.id] ?? 0.55) < (depths[$1.id] ?? 0.55)
        }
    }

    /// Surgical O(degree) update while dragging a single node — zero
    /// O(N) scans and zero full-array GPU uploads when active buffer slots
    /// are idle.
    private func updateDraggedNodePosition(id: String, to pos: CGPoint) {
        store.nodePositions[id] = pos
        let fx = Float(pos.x)
        let fy = Float(pos.y)
        let nIdx = nodeRenderIndex[id]
        if let nIdx, nIdx < renderData.nodes.count {
            renderData.nodes[nIdx].x = fx
            renderData.nodes[nIdx].y = fy
        }
        let incident = incidentEdgesByNode[id] ?? []
        for entry in incident where entry.edgeIndex < renderData.edges.count {
            if entry.isSource {
                renderData.edges[entry.edgeIndex].x0 = fx
                renderData.edges[entry.edgeIndex].y0 = fy
            } else {
                renderData.edges[entry.edgeIndex].x1 = fx
                renderData.edges[entry.edgeIndex].y1 = fy
            }
        }
        if let lIdx = labelIndexByID[id], lIdx < renderData.labelCandidates.count {
            let old = renderData.labelCandidates[lIdx]
            renderData.labelCandidates[lIdx] = OverlayNodeSnapshot(
                id: old.id, label: old.label, world: pos,
                depth: old.depth, seed: old.seed,
                opacity: old.opacity, isSelected: old.isSelected
            )
        }
        if let allLIdx = allLabelIndexByID[id], allLIdx < renderData.allLabelCandidates.count {
            let old = renderData.allLabelCandidates[allLIdx]
            renderData.allLabelCandidates[allLIdx] = OverlayNodeSnapshot(
                id: old.id, label: old.label, world: pos,
                depth: old.depth, seed: old.seed,
                opacity: old.opacity, isSelected: old.isSelected
            )
        }
        if !renderData.bridgeSnapshots.isEmpty,
           let bIdx = renderData.bridgeSnapshots.firstIndex(where: { $0.id == id }) {
            let old = renderData.bridgeSnapshots[bIdx]
            renderData.bridgeSnapshots[bIdx] = OverlayBridgeSnapshot(
                id: old.id, world: pos, depth: old.depth,
                worldRadius: old.worldRadius, seed: old.seed
            )
        }
        if !renderData.heroCandidates.isEmpty,
           let hIdx = renderData.heroCandidates.firstIndex(where: { $0.id == id }) {
            let old = renderData.heroCandidates[hIdx]
            renderData.heroCandidates[hIdx] = HeroNodeCandidate(
                id: old.id, heroName: old.heroName, filePath: old.filePath,
                world: pos, depth: old.depth,
                worldRadius: old.worldRadius, seed: old.seed
            )
        }
        if let htIdx = hitTestIndexByID[id], htIdx < renderData.hitTestEntries.count {
            let old = renderData.hitTestEntries[htIdx]
            renderData.hitTestEntries[htIdx] = HitTestEntry(
                id: old.id, world: pos, depth: old.depth,
                worldRadius: old.worldRadius,
                labelHalfWidth: old.labelHalfWidth,
                labelHalfHeight: old.labelHalfHeight
            )
        }
        if let cIdx = connectHitTestIndexByID[id], cIdx < renderData.connectHitTestEntries.count {
            let old = renderData.connectHitTestEntries[cIdx]
            renderData.connectHitTestEntries[cIdx] = HitTestEntry(
                id: old.id, world: pos, depth: old.depth,
                worldRadius: old.worldRadius,
                labelHalfWidth: old.labelHalfWidth,
                labelHalfHeight: old.labelHalfHeight
            )
        }

        // Try O(degree) surgical GPU buffer patch first; only bump `dataRevision`
        // (full upload) if the active GPU slot is currently mid-frame.
        let patchedInPlace: Bool = {
            guard let nIdx, let renderer = bridge.renderer else { return false }
            return renderer.patchDraggedNode(nodeIndex: nIdx,
                                             x: fx, y: fy,
                                             incidentEdges: incident)
        }()
        if !patchedInPlace {
            dataRevision &+= 1
        }
        overlayRevision &+= 1
    }

    private func updateAllPositionsInPlace(_ positions: [String: CGPoint]) {
        store.nodePositions = positions
        for (id, idx) in nodeRenderIndex where idx < renderData.nodes.count {
            if let p = positions[id] {
                renderData.nodes[idx].x = Float(p.x)
                renderData.nodes[idx].y = Float(p.y)
            }
        }
        for i in 0..<min(renderData.edges.count, edgeEndpoints.count) {
            let ep = edgeEndpoints[i]
            if let p0 = positions[ep.sourceID], let p1 = positions[ep.targetID] {
                renderData.edges[i].x0 = Float(p0.x)
                renderData.edges[i].y0 = Float(p0.y)
                renderData.edges[i].x1 = Float(p1.x)
                renderData.edges[i].y1 = Float(p1.y)
            }
        }
        for i in 0..<renderData.labelCandidates.count {
            let old = renderData.labelCandidates[i]
            if let p = positions[old.id] {
                renderData.labelCandidates[i] = OverlayNodeSnapshot(
                    id: old.id, label: old.label, world: p,
                    depth: old.depth, seed: old.seed,
                    opacity: old.opacity, isSelected: old.isSelected
                )
            }
        }
        for i in 0..<renderData.allLabelCandidates.count {
            let old = renderData.allLabelCandidates[i]
            if let p = positions[old.id] {
                renderData.allLabelCandidates[i] = OverlayNodeSnapshot(
                    id: old.id, label: old.label, world: p,
                    depth: old.depth, seed: old.seed,
                    opacity: old.opacity, isSelected: old.isSelected
                )
            }
        }
        for i in 0..<renderData.bridgeSnapshots.count {
            let old = renderData.bridgeSnapshots[i]
            if let p = positions[old.id] {
                renderData.bridgeSnapshots[i] = OverlayBridgeSnapshot(
                    id: old.id, world: p, depth: old.depth,
                    worldRadius: old.worldRadius, seed: old.seed
                )
            }
        }
        for i in 0..<renderData.heroCandidates.count {
            let old = renderData.heroCandidates[i]
            if let p = positions[old.id] {
                renderData.heroCandidates[i] = HeroNodeCandidate(
                    id: old.id, heroName: old.heroName, filePath: old.filePath,
                    world: p, depth: old.depth,
                    worldRadius: old.worldRadius, seed: old.seed
                )
            }
        }
        for i in 0..<renderData.hitTestEntries.count {
            let old = renderData.hitTestEntries[i]
            if let p = positions[old.id] {
                renderData.hitTestEntries[i] = HitTestEntry(
                    id: old.id, world: p, depth: old.depth,
                    worldRadius: old.worldRadius,
                    labelHalfWidth: old.labelHalfWidth,
                    labelHalfHeight: old.labelHalfHeight
                )
            }
        }
        for i in 0..<renderData.connectHitTestEntries.count {
            let old = renderData.connectHitTestEntries[i]
            if let p = positions[old.id] {
                renderData.connectHitTestEntries[i] = HitTestEntry(
                    id: old.id, world: p, depth: old.depth,
                    worldRadius: old.worldRadius,
                    labelHalfWidth: old.labelHalfWidth,
                    labelHalfHeight: old.labelHalfHeight
                )
            }
        }
        dataRevision &+= 1
        overlayRevision &+= 1
    }

    @ViewBuilder
    private var rendererFailureOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.yellow)
            Text("Metal renderer unavailable")
                .font(.headline)
            Text("Switching to the Canvas renderer automatically. You can also change renderers in the Atlas menu.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 340)
        }
        .padding(20)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Layout pipeline

    private func runLayoutPipeline() async {
        layoutComputeTask?.cancel()
        layoutComputeTask = nil
        rebuildGraphCaches()

        let nodeIDs = Array(store.graph.nodes.keys)
        guard !nodeIDs.isEmpty else {
            store.nodePositions = [:]
            rebuildRenderables()
            store.layoutSettleTick &+= 1
            return
        }
        let nodeSet = Set(nodeIDs)
        let atlasURL = store.writableAtlasURL
        let persisted = LayoutPersistence.load(for: atlasURL)

        func restoreCamera() {
            if let live = store.lastCamera {
                camera = live
                return
            }
            guard let p = persisted else { return }
            camera = GraphRenderer.Camera(
                tx: CGFloat(p.offsetX),
                ty: CGFloat(p.offsetY),
                scale: max(minCameraScale, min(maxCameraScale, CGFloat(p.scale))))
            store.lastCamera = camera
        }

        if nodeSet.isSubset(of: Set(store.nodePositions.keys)) {
            restoreCamera()
            rebuildRenderables()
            store.layoutSettleTick &+= 1
            return
        }

        if let persisted,
           nodeSet.isSubset(of: Set(persisted.cgPositions.keys)),
           (persisted.algorithm ?? .forceDirected) != .forceDirected
               || persisted.tuningVersion == ForceDirectedLayout.tuningVersion {
            var restored = persisted.cgPositions
            noOverlap = persisted.noOverlap ?? false
            if noOverlap {
                let raw = restored
                restored = await Task.detached(priority: .userInitiated) {
                    LayoutEngine.enforceNoOverlap(raw)
                }.value
            }
            store.nodePositions = restored
            restoreCamera()
            layoutAlgorithm = persisted.algorithm ?? .forceDirected
            if let d = persisted.highlightDepth { highlightDepth = max(1, min(4, d)) }
            rebuildRenderables()
            store.layoutSettleTick &+= 1
            return
        }

        let edgePairs = store.graph.edges.map { ($0.sourceID, $0.targetID) }
        store.nodePositions = makeCircularLayout(for: nodeIDs)
        layoutAlgorithm = .circular
        rebuildRenderables()

        let solver = ForceDirectedLayout()
        let shouldEnforceNoOverlap = noOverlap
        let task = Task.detached(priority: .userInitiated) {
            let solved = solver.compute(nodeIDs: nodeIDs, edges: edgePairs)
            return shouldEnforceNoOverlap ? LayoutEngine.enforceNoOverlap(solved) : solved
        }
        layoutComputeTask = task
        let next = await task.value
        guard !task.isCancelled,
              store.graph.nodes.count == nodeIDs.count else {
            store.layoutSettleTick &+= 1
            return
        }
        animatePositions(to: next)
        layoutAlgorithm = .forceDirected
        if store.lastCamera == nil,
           settledViewportSize.width >= 100,
           settledViewportSize.height >= 100 {
            framePositions(Array(next.values),
                           size: settledViewportSize,
                           duoGeo: lastDuoGeo)
        }
        persistLayout(positions: next)
        store.layoutSettleTick &+= 1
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

    private func seedAtmosphereSpecks() {
        guard renderData.specks.isEmpty else { return }
        var rng = SplitMix64Speck(seed: 0xC0FFEE_CAFE_BEEF)
        let count = 140
        let halfWidth: Double = 4000
        let halfHeight: Double = 3000
        renderData.specks = (0..<count).map { _ in
            GraphRenderer.SpeckRenderable(
                x: Float((rng.nextUnit() * 2 - 1) * halfWidth),
                y: Float((rng.nextUnit() * 2 - 1) * halfHeight),
                radius: Float(0.6 + rng.nextUnit() * 1.0),
                phase: Float(rng.nextUnit() * 6.28318)
            )
        }
        speckRevision &+= 1
    }

    // MARK: - Camera fitting / framing (crease-aware on iPhone Duo)

    private func setCamera(_ next: GraphRenderer.Camera) {
        camera = next
        store.lastCamera = next
    }

    private func animateCamera(to target: GraphRenderer.Camera,
                               duration: Double = 0.55) {
        cameraAnimTask?.cancel()
        if reduceMotion {
            setCamera(target)
            return
        }
        let from = camera
        let start = CACurrentMediaTime()
        isCameraAnimating = true
        cameraAnimTask = Task { @MainActor in
            defer { isCameraAnimating = false }
            while !Task.isCancelled {
                let raw = (CACurrentMediaTime() - start) / duration
                if raw >= 1 { break }
                let t = CGFloat(0.5 - 0.5 * cos(.pi * raw))
                setCamera(GraphRenderer.Camera(
                    tx: from.tx + (target.tx - from.tx) * t,
                    ty: from.ty + (target.ty - from.ty) * t,
                    scale: from.scale + (target.scale - from.scale) * t))
                try? await Task.sleep(for: .milliseconds(8))
            }
            if !Task.isCancelled {
                setCamera(target)
            }
        }
    }

    private func frameHighlightedSubnet(size: CGSize, duoGeo: DuoLayoutGeometry) {
        guard size.width > 0, size.height > 0 else { return }
        let positions = targetLayoutPositions ?? store.nodePositions
        let highlighted = highlightedNodeIDs()
        let points = highlighted.compactMap { positions[$0] }
        guard !points.isEmpty else { return }

        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!
        let minY = ys.min()!, maxY = ys.max()!
        let centerWorld: CGPoint = {
            if let sel = selectedNodeID, let p = positions[sel] {
                return p
            }
            return CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        }()
        let centerPF: CGFloat = {
            if let sel = selectedNodeID, let depth = nodeDepths[sel] {
                return GraphProjection.parallaxFactor(depth: depth)
            }
            return 1.0
        }()
        let halfWidthWorld  = max(centerWorld.x - minX, maxX - centerWorld.x)
        let halfHeightWorld = max(centerWorld.y - minY, maxY - centerWorld.y)
        let widthWorld  = max(halfWidthWorld * 2, 1)
        let heightWorld = max(halfHeightWorld * 2, 1)

        let framingRect = duoGeo.primaryFramingRect(in: size)
        let inset: CGFloat = min(140, min(framingRect.width, framingRect.height) * 0.25)
        let availableWidth  = max(framingRect.width  - inset * 2, 160)
        let availableHeight = max(framingRect.height - inset * 2, 160)

        let candidate = min(availableWidth / widthWorld,
                            availableHeight / heightWorld)
        let targetScale = max(0.4, min(candidate, 2.2))

        let biasX = framingRect.midX - size.width / 2
        let biasY = framingRect.midY - size.height / 2

        animateCamera(to: GraphRenderer.Camera(
            tx: (biasX - centerWorld.x * targetScale) / centerPF,
            ty: (biasY - centerWorld.y * targetScale) / centerPF,
            scale: targetScale))
    }

    private func frameAllVisible(size: CGSize, duoGeo: DuoLayoutGeometry) {
        let positions = targetLayoutPositions ?? store.nodePositions
        let points: [CGPoint]
        if let filter = visibleNodeFilter {
            points = store.graph.nodes.values
                .filter(filter)
                .compactMap { positions[$0.id] }
        } else {
            points = Array(positions.values)
        }
        framePositions(points, size: size, duoGeo: duoGeo)
    }

    private func framePositions(_ points: [CGPoint],
                                size: CGSize,
                                duoGeo: DuoLayoutGeometry) {
        guard let target = GraphProjection.framingCamera(
            for: points,
            in: size,
            duoGeo: duoGeo,
            minScale: minCameraScale,
            maxScale: 2.2
        ) else { return }
        animateCamera(to: target)
    }

    // MARK: - Spatial node-creation handoff

    private func consumePendingNewNode(_ pending: PendingNewNode,
                                       size: CGSize,
                                       duoGeo: DuoLayoutGeometry) {
        let spawn: CGPoint = {
            if let p = pending.worldPoint { return p }
            if let sel = selectedNodeID, sel != pending.id,
               let p = store.nodePositions[sel] {
                return CGPoint(x: p.x + 90, y: p.y + 30)
            }
            return .zero
        }()
        store.nodePositions[pending.id] = spawn
        selectedNodeID = pending.id
        rebuildGraphCaches()
        rebuildRenderables()
        persistLayout()
        Task { @MainActor in
            await Task.yield()
            frameHighlightedSubnet(size: size, duoGeo: duoGeo)
        }
        pendingNewNode = nil
    }

    // MARK: - Idle / ambient animation (O(log N), zero allocations)

    private func runAmbientCycle() async {
        try? await Task.sleep(for: .seconds(2))
        while !Task.isCancelled {
            let pause = Double.random(in: 3.5...6.5)
            try? await Task.sleep(for: .seconds(pause))
            if Task.isCancelled { break }
            guard !isRenderPaused,
                  !reduceMotion,
                  !isInteracting,
                  selectedNodeID == nil,
                  let id = pickWeightedNodeID(),
                  id != ambientHighlightID else { continue }
            ambientHighlightID = id
            ambientHighlightStart = GraphDrift.now()
        }
    }

    /// O(log N) binary search over the precomputed cumulative weight table
    /// — zero array copies and zero dictionary lookups.
    private func pickWeightedNodeID() -> String? {
        guard let total = ambientWeightedPool.last?.cumulative, total > 0 else { return nil }
        let target = Int.random(in: 0..<total)
        var lo = 0
        var hi = ambientWeightedPool.count - 1
        while lo < hi {
            let mid = (lo + hi) >> 1
            if ambientWeightedPool[mid].cumulative > target {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return ambientWeightedPool[lo].id
    }

    // MARK: - Layout switching

    private func applyLayout(_ algorithm: LayoutAlgorithm) async {
        let nodeIDs = Array(store.graph.nodes.keys)
        guard !nodeIDs.isEmpty else { return }
        let edgePairs = store.graph.edges.map { ($0.sourceID, $0.targetID) }

        let computed: [String: CGPoint]
        switch algorithm {
        case .forceDirected:
            layoutComputeTask?.cancel()
            let solver = ForceDirectedLayout()
            let task = Task.detached(priority: .userInitiated) {
                solver.compute(nodeIDs: nodeIDs, edges: edgePairs)
            }
            layoutComputeTask = task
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
            let raw = next
            next = await Task.detached(priority: .userInitiated) {
                LayoutEngine.enforceNoOverlap(raw)
            }.value
        }
        guard store.graph.nodes.count == nodeIDs.count else { return }
        animatePositions(to: next)
        layoutAlgorithm = algorithm
        persistLayout(positions: next)
    }

    /// GPU-interpolated layout morph: uploads `from` + `target` positions
    /// ONCE and lets the Metal vertex shader interpolate at native 120 fps
    /// ProMotion cadence (`easeOutQuart`) with ZERO per-frame CPU dictionary
    /// allocations or buffer re-uploads.
    private func animatePositions(to target: [String: CGPoint],
                                  duration: Double = 0.8) {
        cancelActiveMorph()
        let from = store.nodePositions

        // Always commit target positions once so overlays, spatial grid, and
        // GPU vertex buffers hold the exact destination layout.
        updateAllPositionsInPlace(target)
        rebuildHitTestGrids()

        guard !reduceMotion,
              duration > 0.001,
              !renderData.nodes.isEmpty,
              let renderer = bridge.renderer else {
            return
        }

        // Build compact `SIMD2<Float>` start-position array aligned with GPU node indices.
        var fromVecs = [SIMD2<Float>](repeating: .zero, count: renderData.nodes.count)
        for (id, idx) in nodeRenderIndex where idx < fromVecs.count {
            if let f = from[id] {
                fromVecs[idx] = SIMD2(Float(f.x), Float(f.y))
            } else if let t = target[id] {
                fromVecs[idx] = SIMD2(Float(t.x), Float(t.y))
            }
        }

        // Push final target geometry to GPU immediately so the vertex shader
        // can interpolate `mix(morphFrom[iid], target[iid], u.morphT)`.
        renderer.update(nodes: renderData.nodes,
                        edges: renderData.edges,
                        edgeEndpointIndices: renderData.edgeEndpointIndices)
        renderer.updateHighlightFlags(renderData.highlightFlags,
                                      active: renderData.isHighlightActive)

        let startTime = CACurrentMediaTime()
        renderData.activeMorph = LayoutMorphState(
            fromPositions: from,
            startTime: startTime,
            duration: duration
        )
        isLayoutAnimating = true
        targetLayoutPositions = target
        overlayRevision &+= 1

        renderer.beginLayoutMorph(fromPositions: fromVecs,
                                  duration: duration,
                                  startTime: startTime) {
            isLayoutAnimating = false
            targetLayoutPositions = nil
            renderData.activeMorph = nil
            overlayRevision &+= 1
        }

        // Safety cleanup timer in case the MTKView is obscured/paused mid-morph.
        layoutAnimTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000) + 120))
            guard !Task.isCancelled else { return }
            if isLayoutAnimating {
                isLayoutAnimating = false
                targetLayoutPositions = nil
                renderData.activeMorph = nil
                renderer.cancelLayoutMorph()
                overlayRevision &+= 1
            }
        }
    }

    private func persistLayout(positions: [String: CGPoint]? = nil) {
        var snapshot = PersistedLayout()
        snapshot.positions = (positions ?? store.nodePositions)
            .mapValues(PersistedLayout.Point.init)
        snapshot.scale = Double(camera.scale)
        snapshot.offsetX = Double(camera.tx)
        snapshot.offsetY = Double(camera.ty)
        snapshot.algorithm = layoutAlgorithm
        snapshot.noOverlap = noOverlap
        snapshot.highlightDepth = highlightDepth
        snapshot.tuningVersion = ForceDirectedLayout.tuningVersion
        let atlasURL = store.writableAtlasURL
        Task.detached { LayoutPersistence.save(snapshot, for: atlasURL) }
    }

    // MARK: - Input

    @ViewBuilder
    private func inputOverlay(geo: GeometryProxy, duoGeo: DuoLayoutGeometry) -> some View {
        Color.clear
            .contentShape(Rectangle())
            #if os(macOS)
            .background {
                ZStack {
                    CanvasRightClickOverlay { point in
                        triggerRadialMenu(at: point, size: geo.size)
                    }
                    MouseInputMonitor(
                        onScrollAt: { delta, cursor in
                            handleScrollZoom(delta: delta, cursor: cursor, size: geo.size)
                        },
                        onMiddleDrag: { dx, dy in
                            isPanningCanvas = true
                            cameraAnimTask?.cancel()
                            var next = camera
                            next.tx += dx
                            next.ty += dy
                            setCamera(next)
                        },
                        onMiddleDragEnd: {
                            isPanningCanvas = false
                        }
                    )
                }
            }
            #endif
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    // Skip hover hit-testing during active pan/pinch/drag/resize
                    // and ignore tiny sub-2.5pt jitter so pointer movement never
                    // causes frame hitches.
                    guard !isPanningCanvas, !isPinchingCanvas,
                          draggingNodeID == nil, !isResizingViewport else { return }
                    let dx = loc.x - lastHoverPoint.x
                    let dy = loc.y - lastHoverPoint.y
                    if dx * dx + dy * dy < 6.25 { return }
                    lastHoverPoint = loc
                    let hit = nodeAt(screenPoint: loc, size: geo.size)
                    if hit != hoveredNodeID { hoveredNodeID = hit }
                case .ended:
                    if hoveredNodeID != nil { hoveredNodeID = nil }
                }
            }
            .highPriorityGesture(
                MagnificationGesture()
                    .onChanged { value in
                        isPinchingCanvas = true
                        let factor = value / lastMagnification
                        lastMagnification = value
                        cameraAnimTask?.cancel()
                        var next = camera
                        next.scale = max(minCameraScale, min(maxCameraScale, next.scale * factor))
                        setCamera(next)
                    }
                    .onEnded { _ in
                        lastMagnification = 1
                        isPinchingCanvas = false
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 10, coordinateSpace: .local)
                    .onChanged { value in
                        handleDragChanged(value, size: geo.size)
                    }
                    .onEnded { value in
                        handleDragEnded(value, size: geo.size)
                    }
            )
            .onTapGesture { location in
                handleTap(at: location, size: geo.size)
            }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.55, maximumDistance: 8)
                    .simultaneously(with: DragGesture(minimumDistance: 0,
                                                     coordinateSpace: .local))
                    .onEnded { value in
                        guard value.first == true,
                              let drag = value.second else { return }
                        triggerRadialMenu(at: drag.startLocation, size: geo.size)
                    }
            )
    }

    #if os(macOS)
    /// Cursor-anchored scroll-wheel / trackpad zoom on macOS. Keeps the
    /// world point under the pointer stationary while zooming and boosts
    /// ProMotion cadence to 120 fps until the scroll gesture settles.
    private func handleScrollZoom(delta: CGFloat, cursor: CGPoint, size: CGSize) {
        let factor = max(0.5, min(2.0, 1.0 + (delta * 0.0035)))
        let newScale = max(minCameraScale, min(maxCameraScale, camera.scale * factor))
        guard abs(newScale - camera.scale) > 1e-6 else { return }

        cameraAnimTask?.cancel()
        isScrollingCanvas = true
        scrollSettleTask?.cancel()
        scrollSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            isScrollingCanvas = false
        }

        let ratio = newScale / max(camera.scale, 0.0001)
        let dxFromCenter = cursor.x - size.width * 0.5
        let dyFromCenter = cursor.y - size.height * 0.5
        var next = camera
        next.tx = dxFromCenter - (dxFromCenter - camera.tx) * ratio
        next.ty = dyFromCenter - (dyFromCenter - camera.ty) * ratio
        next.scale = newScale
        setCamera(next)
    }
    #endif

    private func triggerRadialMenu(at point: CGPoint, size: CGSize) {
        if let nodeID = nodeAt(screenPoint: point, size: size) {
            Haptics.tap(.medium)
            onLongPressNode?(nodeID, point)
            return
        }
        let world = GraphProjection(camera: camera, viewSize: size)
            .worldPoint(screen: point)
        Haptics.tap(.soft)
        onLongPressEmptyWorld?(world, point)
    }

    private func handleDragChanged(_ value: DragGesture.Value, size: CGSize) {
        if connectingFromID != nil { return }
        if draggingNodeID == nil && !isPanningCanvas {
            if let hit = nodeAt(screenPoint: value.startLocation, size: size) {
                #if os(macOS)
                if NSEvent.modifierFlags.contains(.shift) {
                    connectingFromID = hit
                    selectedNodeID = hit
                    return
                }
                #endif
                cancelActiveMorph()
                draggingNodeID = hit
                selectedNodeID = hit
                nodeDragStartWorld = store.nodePositions[hit]
            } else {
                isPanningCanvas = true
            }
        }
        if let id = draggingNodeID, let start = nodeDragStartWorld {
            let dragged = CGPoint(
                x: start.x + value.translation.width / camera.scale,
                y: start.y + value.translation.height / camera.scale
            )
            updateDraggedNodePosition(id: id, to: dragged)
        } else if isPanningCanvas {
            let delta = CGSize(
                width: value.translation.width - lastPanTranslation.width,
                height: value.translation.height - lastPanTranslation.height)
            lastPanTranslation = value.translation
            cameraAnimTask?.cancel()
            var next = camera
            next.tx += delta.width
            next.ty += delta.height
            setCamera(next)
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, size: CGSize) {
        if connectingFromID != nil {
            commitConnect(at: value.location, size: size)
            lastPanTranslation = .zero
            return
        }
        if draggingNodeID != nil {
            draggingNodeID = nil
            nodeDragStartWorld = nil
            rebuildHitTestGrids()
            persistLayout()
        }
        isPanningCanvas = false
        lastPanTranslation = .zero
    }

    private func handleTap(at point: CGPoint, size: CGSize) {
        if connectingFromID != nil {
            commitConnect(at: point, size: size)
            return
        }
        if let hit = nodeAt(screenPoint: point, size: size) {
            selectedNodeID = hit
            return
        }
        if let id = selectedNodeID,
           isTapInsideSelectionHalo(at: point, of: id, size: size) {
            return
        }
        selectedNodeID = nil
    }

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
                return
            }
            if let t = store.graph.nodes[target] {
                store.loadStatus = "Linked → \(t.label)"
            }
            Haptics.tap(.medium)
            connectingFromID = nil
            return
        }
        let world = GraphProjection(camera: camera, viewSize: size)
            .worldPoint(screen: endPoint)
        let cb = onConnectDropEmpty
        let sid = sourceID
        connectingFromID = nil
        cb?(sid, world)
    }

    @ViewBuilder
    private func connectRubberBand(projection: GraphProjection) -> some View {
        if let sourceID = connectingFromID,
           let srcScreen = screenPosition(for: sourceID, projection: projection) {
            ZStack(alignment: .topLeading) {
                Circle()
                    .stroke(Self.selectionGold.opacity(0.55), lineWidth: 2)
                    .frame(width: 38, height: 38)
                    .position(srcScreen)

                if let targetID = hoveredNodeID,
                   targetID != sourceID,
                   let tgtScreen = screenPosition(for: targetID, projection: projection) {
                    Path { path in
                        path.move(to: srcScreen)
                        path.addLine(to: tgtScreen)
                    }
                    .stroke(Self.selectionGold.opacity(0.75),
                            style: StrokeStyle(lineWidth: 2.5,
                                               lineCap: .round,
                                               dash: [6, 4]))
                    Circle()
                        .stroke(Self.selectionGold.opacity(0.85), lineWidth: 2.5)
                        .frame(width: 42, height: 42)
                        .position(tgtScreen)
                }
            }
            .animation(.easeOut(duration: 0.15), value: hoveredNodeID)
        }
    }

    private func screenPosition(for nodeID: String,
                                projection: GraphProjection) -> CGPoint? {
        guard let p = store.nodePositions[nodeID] else { return nil }
        return projection.screenPoint(world: p,
                                      depth: nodeDepths[nodeID] ?? 0.55)
    }

    private func isTapInsideSelectionHalo(at screenPoint: CGPoint,
                                          of nodeID: String,
                                          size: CGSize) -> Bool {
        let projection = GraphProjection(camera: camera, viewSize: size)
        guard let p = store.nodePositions[nodeID] else { return false }
        let depth = nodeDepths[nodeID] ?? 0.55
        let s = projection.screenPoint(world: p, depth: depth)
        let d = hypot(s.x - screenPoint.x, s.y - screenPoint.y)
        let haloRadius = projection.screenRadius(
            worldRadius: nodeRadii[nodeID] ?? 10, depth: depth) + 14 + 8
        return d < haloRadius
    }

    // MARK: - Renderable extraction

    private let dimOpacity: Float = 0.10

    static func hashSeed(for id: String) -> Float {
        let bucket = UInt32(truncatingIfNeeded: id.hashValue) & 0xFFFF
        return Float(bucket) / Float(0xFFFF)
    }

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

    private func buildNodeRenderablesAndOverlays(visibleSet: Set<String>?) {
        var nodesOut: [GraphRenderer.NodeRenderable] = []
        var indexByID: [String: Int] = [:]
        var allLabelsOut: [OverlayNodeSnapshot] = []
        var heroesOut: [HeroNodeCandidate] = []
        var bridgesOut: [OverlayBridgeSnapshot] = []
        var hitAll: [HitTestEntry] = []

        nodesOut.reserveCapacity(depthOrderedNodes.count)
        indexByID.reserveCapacity(depthOrderedNodes.count)
        allLabelsOut.reserveCapacity(depthOrderedNodes.count)
        hitAll.reserveCapacity(depthOrderedNodes.count)

        let estFontSize: CGFloat = 12
        let glyphW: CGFloat = estFontSize * 0.62
        let labelHalfH: CGFloat = (estFontSize * 1.25) / 2 + 6

        for node in depthOrderedNodes {
            let id = node.id
            if let visibleSet, !visibleSet.contains(id) { continue }
            guard let pos = store.nodePositions[id] else { continue }
            let depth = nodeDepths[id] ?? 0.55
            let seed = nodeSeeds[id] ?? Self.hashSeed(for: id)
            let worldR = nodeRadii[id] ?? 10

            let radius = Float(worldR * GraphProjection.depthSizeMultiplier(depth: depth))
            let (tr, tg, tb, ta) = typeRGBA[node.type ?? ""] ?? Self.defaultNodeColor
            let desaturation = Float(1.0 - depth) * 0.55
            let (r, g, b) = desaturatedRGB((tr, tg, tb), by: desaturation)
            let depthOpacityMul = 0.55 + 0.45 * depth
            // Store full-highlight base alpha + lightFill = 1; selection dimming
            // is applied dynamically in the GPU vertex shader via `nodeFlags`.
            let baseOpacity = Float(depthOpacityMul) * ta

            indexByID[id] = nodesOut.count
            nodesOut.append(GraphRenderer.NodeRenderable(
                x: Float(pos.x), y: Float(pos.y),
                radius: radius, hashSeed: seed,
                r: r, g: g, b: b, a: baseOpacity,
                depth: Float(depth),
                lightFill: 1))

            let entry = HitTestEntry(
                id: id,
                world: pos,
                depth: depth,
                worldRadius: worldR,
                labelHalfWidth: (CGFloat(node.label.count) * glyphW) / 2 + 8,
                labelHalfHeight: labelHalfH
            )
            hitAll.append(entry)

            allLabelsOut.append(OverlayNodeSnapshot(
                id: id,
                label: node.label,
                world: pos,
                depth: depth,
                seed: seed,
                opacity: max(0.85, depthOpacityMul),
                isSelected: false))

            if let hero = node.attributes["hero"], !hero.isEmpty {
                heroesOut.append(HeroNodeCandidate(
                    id: id,
                    heroName: hero,
                    filePath: node.filePath,
                    world: pos,
                    depth: depth,
                    worldRadius: worldR,
                    seed: seed))
            }

            if bridgeNodeIDs.contains(id) {
                bridgesOut.append(OverlayBridgeSnapshot(
                    id: id,
                    world: pos,
                    depth: depth,
                    worldRadius: worldR,
                    seed: seed))
            }
        }

        allLabelsOut.sort { a, b in
            let degA = adjacency[a.id]?.count ?? 0
            let degB = adjacency[b.id]?.count ?? 0
            return degA > degB
        }

        var allLIndex: [String: Int] = [:]
        allLIndex.reserveCapacity(allLabelsOut.count)
        for (i, item) in allLabelsOut.enumerated() {
            allLIndex[item.id] = i
        }

        // Store hit-test table front-to-back (present era first).
        hitAll.reverse()

        var cIdx: [String: Int] = [:]
        cIdx.reserveCapacity(hitAll.count)
        for (i, e) in hitAll.enumerated() { cIdx[e.id] = i }

        renderData.nodes = nodesOut
        nodeRenderIndex = indexByID
        renderData.allLabelCandidates = allLabelsOut
        allLabelIndexByID = allLIndex
        renderData.heroCandidates = heroesOut
        renderData.bridgeSnapshots = bridgesOut
        renderData.connectHitTestEntries = hitAll
        connectHitTestIndexByID = cIdx
        renderData.connectHitTestGrid.rebuild(from: hitAll)
    }

    private func rebuildHitTestGrids() {
        renderData.connectHitTestGrid.rebuild(from: renderData.connectHitTestEntries)
        if selectedNodeID == nil {
            renderData.hitTestGrid = renderData.connectHitTestGrid
        } else {
            renderData.hitTestGrid.rebuild(from: renderData.hitTestEntries)
        }
    }

    private func buildEdgeRenderables(visibleSet: Set<String>?) {
        let edgeAlpha: Float = 0.50
        var outEdges: [GraphRenderer.EdgeRenderable] = []
        var outEndpoints: [(String, String)] = []
        var outEndpointIndices: [SIMD2<UInt32>] = []
        var incident: [String: [(Int, Bool)]] = [:]
        outEdges.reserveCapacity(store.graph.edges.count)
        outEndpoints.reserveCapacity(store.graph.edges.count)
        outEndpointIndices.reserveCapacity(store.graph.edges.count)
        incident.reserveCapacity(store.graph.nodes.count)

        for edge in store.graph.edges {
            if let visibleSet,
               !(visibleSet.contains(edge.sourceID) && visibleSet.contains(edge.targetID)) {
                continue
            }
            guard let srcIdx = nodeRenderIndex[edge.sourceID],
                  let dstIdx = nodeRenderIndex[edge.targetID],
                  let src = store.graph.nodes[edge.sourceID],
                  let dst = store.graph.nodes[edge.targetID],
                  let p0 = store.nodePositions[edge.sourceID],
                  let p1 = store.nodePositions[edge.targetID] else { continue }
            let dA = nodeDepths[edge.sourceID] ?? 0.55
            let dB = nodeDepths[edge.targetID] ?? 0.55
            let (sr, sg, sb, _) = typeRGBA[src.type ?? ""] ?? Self.defaultNodeColor
            let (tr, tg, tb, _) = typeRGBA[dst.type ?? ""] ?? Self.defaultNodeColor
            let (r0, g0, b0) = desaturatedRGB((sr, sg, sb), by: Float(1.0 - dA) * 0.55)
            let (r1, g1, b1) = desaturatedRGB((tr, tg, tb), by: Float(1.0 - dB) * 0.55)
            let a0 = edgeAlpha * Float(0.55 + 0.45 * dA)
            let a1 = edgeAlpha * Float(0.55 + 0.45 * dB)
            let curveSign: Float = (abs(edge.id.hashValue) & 1) == 0 ? 1 : -1

            let idx = outEdges.count
            outEdges.append(GraphRenderer.EdgeRenderable(
                x0: Float(p0.x), y0: Float(p0.y),
                seed0: nodeSeeds[edge.sourceID] ?? Self.hashSeed(for: edge.sourceID),
                depth0: Float(dA),
                r0: r0, g0: g0, b0: b0, a0: a0,
                x1: Float(p1.x), y1: Float(p1.y),
                seed1: nodeSeeds[edge.targetID] ?? Self.hashSeed(for: edge.targetID),
                depth1: Float(dB),
                r1: r1, g1: g1, b1: b1, a1: a1,
                curveSign: curveSign))
            outEndpoints.append((edge.sourceID, edge.targetID))
            outEndpointIndices.append(SIMD2(UInt32(srcIdx), UInt32(dstIdx)))
            incident[edge.sourceID, default: []].append((idx, true))
            incident[edge.targetID, default: []].append((idx, false))
        }

        renderData.edges = outEdges
        renderData.edgeEndpointIndices = outEndpointIndices
        edgeEndpoints = outEndpoints
        incidentEdgesByNode = incident
    }

    // MARK: - Zero-allocation O(1) spatial-grid hit testing (front-to-back)

    private func nodeAt(screenPoint: CGPoint, size: CGSize) -> String? {
        let projection = GraphProjection(camera: camera, viewSize: size)
        if connectingFromID != nil {
            return renderData.connectHitTestGrid.hitTest(
                screenPoint: screenPoint,
                entries: renderData.connectHitTestEntries,
                projection: projection
            )
        }
        return renderData.hitTestGrid.hitTest(
            screenPoint: screenPoint,
            entries: renderData.hitTestEntries,
            projection: projection
        )
    }

    // MARK: - Helper utilities

    #if os(macOS)
    private func noteURL(for node: Node) -> URL? {
        if let path = node.filePath { return URL(fileURLWithPath: path) }
        return node.file
    }
    #endif
}

// MARK: - Deterministic RNG for the atmosphere speck field

private struct SplitMix64Speck {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

// MARK: - Bridge / Container

@MainActor
final class MetalBridge: ObservableObject {
    weak var metalView: MTKView?
    weak var renderer: GraphRenderer?
    @Published var rendererFailed: Bool = false
}

struct MetalContainer: _ViewRepresentable {
    @ObservedObject var bridge: MetalBridge
    let renderData: GraphRenderData
    var camera: GraphRenderer.Camera
    var dataRevision: Int
    var highlightRevision: Int
    var speckRevision: Int
    var isInteractive: Bool
    var isPaused: Bool
    var reduceMotion: Bool = false

    @MainActor
    final class Coordinator {
        var renderer: GraphRenderer?
        var lastUploadedRevision: Int = -1
        var lastHighlightRevision: Int = -1
        var lastSpeckRevision: Int = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if canImport(AppKit)
    func makeNSView(context: Context) -> MTKView {
        let view = GraphMacMTKView(frame: .zero, device: nil)
        if let renderer = GraphRenderer(mtkView: view) {
            context.coordinator.renderer = renderer
            bridge.renderer = renderer
            bridge.rendererFailed = false
        } else {
            bridge.rendererFailed = true
        }
        bridge.metalView = view
        return view
    }
    func updateNSView(_ nsView: MTKView, context: Context) {
        applyUpdate(view: nsView, context: context)
    }
    #endif

    #if canImport(UIKit)
    func makeUIView(context: Context) -> MTKView {
        let view = GraphMTKView(frame: .zero, device: nil)
        if let renderer = GraphRenderer(mtkView: view) {
            context.coordinator.renderer = renderer
            bridge.renderer = renderer
            bridge.rendererFailed = false
        } else {
            bridge.rendererFailed = true
        }
        bridge.metalView = view
        return view
    }
    func updateUIView(_ uiView: MTKView, context: Context) {
        if let duoView = uiView as? GraphMTKView {
            duoView.syncDisplayScale()
        }
        applyUpdate(view: uiView, context: context)
    }
    #endif

    private func applyUpdate(view: MTKView, context: Context) {
        guard let renderer = context.coordinator.renderer else { return }
        renderer.camera = camera
        renderer.setReduceMotion(reduceMotion)
        renderer.setInteractionActive(isInteractive)
        renderer.setPaused(isPaused)
        if context.coordinator.lastUploadedRevision != dataRevision {
            renderer.update(nodes: renderData.nodes,
                            edges: renderData.edges,
                            edgeEndpointIndices: renderData.edgeEndpointIndices)
            context.coordinator.lastUploadedRevision = dataRevision
            // Ensure highlight buffer matches the freshly-uploaded node count.
            renderer.updateHighlightFlags(renderData.highlightFlags,
                                          active: renderData.isHighlightActive)
            context.coordinator.lastHighlightRevision = highlightRevision
        } else if context.coordinator.lastHighlightRevision != highlightRevision {
            renderer.updateHighlightFlags(renderData.highlightFlags,
                                          active: renderData.isHighlightActive)
            context.coordinator.lastHighlightRevision = highlightRevision
        }
        if context.coordinator.lastSpeckRevision != speckRevision {
            renderer.updateSpecks(renderData.specks)
            context.coordinator.lastSpeckRevision = speckRevision
        }
    }
}
