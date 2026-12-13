import Testing
import CoreGraphics
import SwiftUI
import Metal
import MetalKit
@testable import TerraCognitaKit

@Suite("High-speed Metal renderer & iPhone Duo layout")
struct RenderingAndDuoTests {

    @Test("Metal instance structs match exact shader byte strides")
    func metalStructStrides() {
        #expect(MemoryLayout<GraphRenderer.NodeRenderable>.stride == 32)
        #expect(MemoryLayout<GraphRenderer.EdgeRenderable>.stride == 48)
        #expect(MemoryLayout<GraphRenderer.SpeckRenderable>.stride == 16)
    }

    @Test("Metal shader source compiles and builds all four pipelines")
    @MainActor
    func metalShaderAndPipelinesCompile() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            // Headless VM without GPU — skip gracefully.
            return
        }
        let first = GraphMetalPipelineCache.entry(for: device, pixelFormat: .bgra8Unorm)
        let second = GraphMetalPipelineCache.entry(for: device, pixelFormat: .bgra8Unorm)
        #expect(first != nil, "GraphShaderSource.metal must compile and link all 4 render pipelines")
        #expect(first === second, "Pipeline cache should return the cached entry without recompiling")
    }

    @Test("Shared node radius curve stays in the 5–64 band")
    func sharedNodeRadiusCurve() {
        #expect(GraphStore.nodeRadius(forDegree: 0) == 5.0)
        #expect(GraphStore.nodeRadius(forDegree: 4) == 15.0)
        #expect(GraphStore.nodeRadius(forDegree: 1000) == 64.0)
    }

    @Test("DuoLayoutGeometry biases framing away from vertical hinge in book pose")
    func duoBookPoseFraming() {
        let size = CGSize(width: 626, height: 890)
        let hinge = CGRect(x: 310, y: 0, width: 6, height: 890)
        let geo = DuoLayoutGeometry(divisionRect: hinge,
                                    posture: .partiallyOpen(angleDegrees: 130))
        let rect = geo.primaryFramingRect(in: size)
        #expect(rect.maxX <= hinge.minX, "Book pose framing should not straddle the vertical crease")
        #expect(rect.width == 310)
    }

    @Test("DuoLayoutGeometry biases framing to upper half in tabletop pose")
    func duoTabletopPoseFraming() {
        let size = CGSize(width: 890, height: 626)
        let hinge = CGRect(x: 0, y: 310, width: 890, height: 6)
        let geo = DuoLayoutGeometry(divisionRect: hinge,
                                    posture: .partiallyOpen(angleDegrees: 110))
        let rect = geo.primaryFramingRect(in: size)
        #expect(rect.maxY <= hinge.minY, "Tabletop pose framing should keep canvas in upper half")
        #expect(rect.height == 310)
    }

    @Test("DuoLayoutGeometry returns full viewport when flat open")
    func duoFullyOpenUsesFullViewport() {
        let size = CGSize(width: 626, height: 890)
        let hinge = CGRect(x: 310, y: 0, width: 6, height: 890)
        let geo = DuoLayoutGeometry(divisionRect: hinge, posture: .fullyOpen)
        let rect = geo.primaryFramingRect(in: size)
        #expect(rect == CGRect(origin: .zero, size: size))
    }

    @Test("Radial clamping keeps wheel inside narrow cover display and off hinge crease")
    func duoRadialClamping() {
        let coverSize = CGSize(width: 340, height: 740)
        let coverGeo = DuoLayoutGeometry(divisionRect: nil, posture: .closed)
        let safe = EdgeInsets(top: 50, leading: 0, bottom: 34, trailing: 0)
        let edgeTap = CGPoint(x: 10, y: 20)
        let clampedCover = coverGeo.clampRadialCenter(edgeTap,
                                                      wheelRadius: 120,
                                                      in: coverSize,
                                                      safeArea: safe)
        #expect(clampedCover.x >= 120)
        #expect(clampedCover.y >= 50 + 44 + 120)

        let innerSize = CGSize(width: 626, height: 890)
        let hinge = CGRect(x: 310, y: 0, width: 6, height: 890)
        let innerGeo = DuoLayoutGeometry(divisionRect: hinge,
                                         posture: .partiallyOpen(angleDegrees: 125))
        let nearCrease = CGPoint(x: 300, y: 400)
        let nudged = innerGeo.clampRadialCenter(nearCrease,
                                                wheelRadius: 100,
                                                in: innerSize,
                                                safeArea: EdgeInsets())
        #expect(nudged.x <= hinge.minX - 80, "Wheel pressed left of crease should stay clear of the hinge")
    }

    @Test("GraphProjection.scaledCamera preserves world center and fill ratio across window/screen transitions")
    func proportionalCameraScalingAcrossSizes() {
        let initial = GraphRenderer.Camera(tx: -120, ty: 80, scale: 1.0)
        let small = CGSize(width: 400, height: 600)
        let large = CGSize(width: 800, height: 1200) // exact 2× linear scale
        let scaled = GraphProjection.scaledCamera(initial,
                                                  from: small,
                                                  to: large,
                                                  minScale: 0.002,
                                                  maxScale: 8.0)
        #expect(abs(scaled.scale - 2.0) < 0.001)
        #expect(abs(scaled.tx - (-240)) < 0.001)
        #expect(abs(scaled.ty - 160) < 0.001)

        // Verify the world point at the old viewport center stays at the new viewport center.
        let pOld = GraphProjection(camera: initial, viewSize: small)
        let pNew = GraphProjection(camera: scaled, viewSize: large)
        let worldCenter = pOld.worldPoint(screen: CGPoint(x: small.width / 2, y: small.height / 2))
        let mappedCenter = pNew.screenPoint(world: worldCenter, depth: 1.0)
        #expect(abs(mappedCenter.x - large.width / 2) < 0.01)
        #expect(abs(mappedCenter.y - large.height / 2) < 0.01)
    }

    @Test("GraphProjection round-trips world ↔ screen and applies parallax + radius clamps")
    func projectionRoundTripAndParallax() {
        let cam = GraphRenderer.Camera(tx: 75, ty: -42, scale: 1.45)
        let proj = GraphProjection(camera: cam, viewSize: CGSize(width: 1280, height: 800))

        let world = CGPoint(x: 210.5, y: -133.25)
        let screenFG = proj.screenPoint(world: world, depth: 1.0)
        let roundTripped = proj.worldPoint(screen: screenFG)
        #expect(abs(roundTripped.x - world.x) < 0.001)
        #expect(abs(roundTripped.y - world.y) < 0.001)

        // Deep-past nodes (depth = 0) track pan at 0.55× rather than 1.0×.
        let screenBG = proj.screenPoint(world: .zero, depth: 0.0)
        #expect(abs((screenBG.x - 640) - 75 * 0.55) < 0.001)
        #expect(abs((screenBG.y - 400) - (-42) * 0.55) < 0.001)

        // Soft zoom factor stays clamped to [0.55, 1.9].
        let tinyZoom = GraphProjection(camera: .init(tx: 0, ty: 0, scale: 0.01),
                                       viewSize: CGSize(width: 800, height: 600))
        let hugeZoom = GraphProjection(camera: .init(tx: 0, ty: 0, scale: 25.0),
                                       viewSize: CGSize(width: 800, height: 600))
        #expect(tinyZoom.zoomFactor == 0.55)
        #expect(hugeZoom.zoomFactor == 1.9)
    }

    @Test("GraphProjection.scaledCamera guards degenerate viewports and respects scale clamps")
    func scaledCameraGuardsAndClamps() {
        let initial = GraphRenderer.Camera(tx: 50, ty: -30, scale: 1.0)
        // Sub-100pt degenerate layout ticks must never corrupt the camera.
        let degenerate = GraphProjection.scaledCamera(initial,
                                                      from: CGSize(width: 0, height: 0),
                                                      to: CGSize(width: 1200, height: 800),
                                                      minScale: 0.002,
                                                      maxScale: 8.0)
        #expect(degenerate == initial)

        // Clamp near maxScale and scale translation by the actual applied factor.
        let highCam = GraphRenderer.Camera(tx: 100, ty: -50, scale: 6.0)
        let clamped = GraphProjection.scaledCamera(highCam,
                                                   from: CGSize(width: 400, height: 400),
                                                   to: CGSize(width: 1600, height: 1600),
                                                   minScale: 0.002,
                                                   maxScale: 8.0)
        #expect(clamped.scale == 8.0)
        let appliedRatio: CGFloat = 8.0 / 6.0
        #expect(abs(clamped.tx - 100 * appliedRatio) < 0.01)
        #expect(abs(clamped.ty - (-50) * appliedRatio) < 0.01)
    }

    @Test("desaturatedRGB preserves identity at 0 and collapses to neutral gray at 1")
    func desaturatedRGBBounds() {
        let vivid: (Float, Float, Float) = (0.9, 0.2, 0.4)
        let same = desaturatedRGB(vivid, by: 0)
        #expect(same.0 == vivid.0 && same.1 == vivid.1 && same.2 == vivid.2)

        let gray = desaturatedRGB(vivid, by: 1)
        #expect(abs(gray.0 - gray.1) < 0.0001)
        #expect(abs(gray.1 - gray.2) < 0.0001)

        let alreadyGray: (Float, Float, Float) = (0.5, 0.5, 0.5)
        let unchanged = desaturatedRGB(alreadyGray, by: 0.7)
        #expect(unchanged.0 == 0.5 && unchanged.1 == 0.5 && unchanged.2 == 0.5)
    }

    @Test("GraphRenderer uploads pooled buffers and switches adaptive ProMotion cadence")
    @MainActor
    func metalRendererBufferPoolingAndCadence() {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        #if canImport(AppKit)
        let view = GraphMacMTKView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), device: nil)
        // Guard against resize squash/stretch regressions on macOS.
        #expect(view.layerContentsRedrawPolicy == .duringViewResize)
        #expect(view.layerContentsPlacement == .center)
        // Guard against MTKView stealing right-click context menus or gestures from SwiftUI inputOverlay.
        #expect(view.hitTest(NSPoint(x: 400, y: 300)) == nil)
        let rightClickView = RightClickCatcherView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        #expect(rightClickView.isFlipped == true)
        #expect(rightClickView.hitTest(NSPoint(x: 400, y: 300)) == nil)
        #else
        let view = GraphMTKView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), device: nil)
        #expect(view.isUserInteractionEnabled == false)
        #endif

        guard let renderer = GraphRenderer(mtkView: view) else {
            Issue.record("GraphRenderer failed to initialize on a Metal-capable device")
            return
        }

        // Starts in power-saving 30 fps idle cadence, boosts to 120 fps on interaction.
        #expect(view.preferredFramesPerSecond == 30)
        renderer.setInteractionActive(true)
        #expect(view.preferredFramesPerSecond == 120)
        renderer.setInteractionActive(false)
        #expect(view.preferredFramesPerSecond == 30)

        renderer.setPaused(true)
        #expect(view.isPaused == true)
        renderer.setPaused(false)
        #expect(view.isPaused == false)

        // Upload multiple batches to exercise buffer pool reuse and growth.
        let nodes = (0..<500).map { i in
            GraphRenderer.NodeRenderable(
                x: Float(i), y: Float(-i), radius: 10, hashSeed: 0.5,
                r: 0.3, g: 0.7, b: 1.0, a: 1.0, depth: 0.8, lightFill: 1
            )
        }
        var edges: [GraphRenderer.EdgeRenderable] = []
        edges.reserveCapacity(1200)
        for i in 0..<1200 {
            let x0 = Float(i)
            let x1 = Float(i + 1)
            let sign: Float = (i & 1) == 0 ? 1 : -1
            edges.append(GraphRenderer.EdgeRenderable(
                x0: x0, y0: 0, seed0: 0.1, depth0: 0.5,
                r0: 0.4, g0: 0.6, b0: 0.9, a0: 0.5,
                x1: x1, y1: 10, seed1: 0.2, depth1: 0.9,
                r1: 0.8, g1: 0.4, b1: 0.5, a1: 0.5,
                curveSign: sign
            ))
        }
        let specks = (0..<140).map { i in
            GraphRenderer.SpeckRenderable(x: Float(i), y: Float(i), radius: 1.0, phase: 0.5)
        }
        renderer.updateSpecks(specks)
        renderer.update(nodes: nodes, edges: edges)
        renderer.update(nodes: nodes + nodes, edges: edges)

        // Opaque Metal background pass eliminates alpha compositing over SwiftUI.
        #if canImport(AppKit)
        #expect(view.layer?.isOpaque == true)
        #else
        #expect(view.isOpaque == true)
        #endif

        // Surgical drag patching succeeds when active buffer slots are idle.
        let patched = renderer.patchDraggedNode(
            nodeIndex: 0, x: 42.0, y: -18.0,
            incidentEdges: [(edgeIndex: 0, isSource: true)]
        )
        #expect(patched == true)

        // Reduce Motion pauses idle GPU redraws when not interacting.
        renderer.setReduceMotion(true)
        #expect(view.isPaused == true)
        renderer.setInteractionActive(true)
        #expect(view.isPaused == false)
        renderer.setReduceMotion(false)
        renderer.setInteractionActive(false)

        // GPU fast-path selection highlight flags upload cleanly without geometry rebuilds.
        let endpoints = (0..<edges.count).map { i in
            SIMD2<UInt32>(UInt32(i % nodes.count), UInt32((i + 1) % nodes.count))
        }
        renderer.update(nodes: nodes, edges: edges, edgeEndpointIndices: endpoints)
        var flags = [UInt8](repeating: 0, count: nodes.count)
        flags[0] = 1
        flags[1] = 1
        renderer.updateHighlightFlags(flags, active: true)
        #expect(renderer.isHighlightActive == true)
        renderer.updateHighlightFlags([], active: false)
        #expect(renderer.isHighlightActive == false)

        // GPU layout morph boosts to 120 fps and drops cleanly back to 30 fps on cancel/complete.
        let fromPositions = (0..<nodes.count).map { i in SIMD2<Float>(Float(-i), Float(i)) }
        renderer.beginLayoutMorph(fromPositions: fromPositions, duration: 0.8)
        #expect(renderer.isMorphing == true)
        #expect(view.preferredFramesPerSecond == 120)
        renderer.cancelLayoutMorph()
        #expect(renderer.isMorphing == false)
        #expect(view.preferredFramesPerSecond == 30)
    }

    @Test("LayoutMorphState matches GPU easeOutQuart interpolation curve")
    func layoutMorphStateEasingCurve() {
        let morph = LayoutMorphState(
            fromPositions: ["a": CGPoint(x: 0, y: 100)],
            startTime: 10.0,
            duration: 1.0
        )
        let target = CGPoint(x: 100, y: 0)
        // t = 0 -> exact start
        #expect(morph.currentWorld(for: "a", target: target, now: 10.0) == CGPoint(x: 0, y: 100))
        // t = 0.5 -> easeOutQuart(0.5) = 1 - 0.5^4 = 0.9375
        let mid = morph.currentWorld(for: "a", target: target, now: 10.5)
        #expect(abs(mid.x - 93.75) < 0.001)
        #expect(abs(mid.y - 6.25) < 0.001)
        // t >= 1 -> exact target
        #expect(morph.currentWorld(for: "a", target: target, now: 11.2) == target)
    }

    @Test("HitTestSpatialGrid matches front-to-back ordering across parallax depth planes at scale")
    func spatialGridHitTestingParity() {
        var entries: [HitTestEntry] = []
        entries.reserveCapacity(600)
        // Front-to-back ordering: depth = 1.0 first, depth = 0.0 last.
        for i in 0..<600 {
            let depth = Double(600 - i) / 600.0
            let row = i / 25
            let col = i % 25
            entries.append(HitTestEntry(
                id: "n\(i)",
                world: CGPoint(x: CGFloat(col * 90 - 1000), y: CGFloat(row * 90 - 1000)),
                depth: depth,
                worldRadius: 12,
                labelHalfWidth: 40,
                labelHalfHeight: 12
            ))
        }
        var grid = HitTestSpatialGrid(cellSize: 256)
        grid.rebuild(from: entries)

        let proj = GraphProjection(
            camera: GraphRenderer.Camera(tx: 140, ty: -85, scale: 1.15),
            viewSize: CGSize(width: 1200, height: 800)
        )

        // Verify hits for nodes at foreground, mid-depth, and deep-past parallax planes.
        for idx in [5, 250, 580] {
            let target = entries[idx]
            let screen = proj.screenPoint(world: target.world, depth: target.depth)
            let hit = grid.hitTest(screenPoint: screen, entries: entries, projection: proj)
            #expect(hit != nil, "Spatial grid should find a node at projected position of \(target.id)")
        }

        // Far empty space returns nil.
        let miss = grid.hitTest(screenPoint: CGPoint(x: -5000, y: -5000),
                                entries: entries,
                                projection: proj)
        #expect(miss == nil)
    }

    @Test("HeroImageLoader resolves direct paths before falling back to recursive scan")
    func heroImageLoaderDirectResolution() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tc-hero-test-\(UUID().uuidString)")
        let sub = root.appendingPathComponent("notes", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let localImg = sub.appendingPathComponent("cover.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: localImg)

        let resolved = HeroImageLoader.resolveURL(named: "cover.png", near: sub, atlas: root)
        #expect(resolved?.standardizedFileURL == localImg.standardizedFileURL)
    }

    @Test("GraphProjection.framingCamera fits all points cleanly and respects Duo hinge regions")
    func framingCameraFitsAllPointsAndRespectsDuo() {
        let viewport = CGSize(width: 1200, height: 800)

        // Empty points or zero-sized viewport returns nil safely.
        #expect(GraphProjection.framingCamera(for: [], in: viewport) == nil)
        #expect(GraphProjection.framingCamera(for: [.zero], in: .zero) == nil)

        // Off-center graph cloud should project its bounding-box center onto viewport center
        // and keep every corner inside the viewport.
        let cloud = [
            CGPoint(x: 500, y: -300),
            CGPoint(x: 2500, y: -300),
            CGPoint(x: 500, y: 900),
            CGPoint(x: 2500, y: 900),
        ]
        guard let cam = GraphProjection.framingCamera(for: cloud, in: viewport) else {
            Issue.record("Expected non-nil framing camera for valid cloud")
            return
        }
        let proj = GraphProjection(camera: cam, viewSize: viewport)
        let centerScreen = proj.screenPoint(world: CGPoint(x: 1500, y: 300), depth: 1.0)
        #expect(abs(centerScreen.x - viewport.width / 2) < 0.5)
        #expect(abs(centerScreen.y - viewport.height / 2) < 0.5)
        for pt in cloud {
            let s = proj.screenPoint(world: pt, depth: 1.0)
            #expect(s.x > 0 && s.x < viewport.width)
            #expect(s.y > 0 && s.y < viewport.height)
        }

        // iPhone Duo book pose biases framing center into the left pane away from the hinge.
        let duoSize = CGSize(width: 626, height: 890)
        let hinge = CGRect(x: 310, y: 0, width: 6, height: 890)
        let bookGeo = DuoLayoutGeometry(divisionRect: hinge, posture: .partiallyOpen(angleDegrees: 125))
        guard let duoCam = GraphProjection.framingCamera(for: cloud, in: duoSize, duoGeo: bookGeo) else {
            Issue.record("Expected non-nil Duo framing camera")
            return
        }
        let duoProj = GraphProjection(camera: duoCam, viewSize: duoSize)
        let duoCenter = duoProj.screenPoint(world: CGPoint(x: 1500, y: 300), depth: 1.0)
        #expect(duoCenter.x < hinge.minX, "Book pose should frame the graph on the left half off the crease")
    }
}
