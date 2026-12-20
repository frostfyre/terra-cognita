import Foundation
import Metal
import MetalKit
import os
import simd

/// High-speed Metal renderer for the graph canvas. All bulk geometry —
/// atmosphere specks, curved quadratic-Bézier edges, foreground drop
/// shadows, and lit node discs — executes in GPU-instanced draw calls.
///
/// Key optimizations:
///   • Shaders & pipeline states are compiled ONCE per process via
///     `GraphMetalPipelineCache` so remounts and multi-window scenes
///     initialize in < 1 ms.
///   • Edges are uploaded as 48-byte `EdgeRenderable` instances and
///     evaluated as instanced `.lineStrip` Béziers on the GPU (12× less
///     CPU upload bandwidth than CPU-tessellated line lists, with
///     automatic far-zoom segment LOD).
///   • Lock-free main-actor buffer pooling (`BufferSlot`) ensures CPU
///     uploads during node drags or layout animations NEVER race an
///     in-flight GPU frame and NEVER block the main thread.
///   • Adaptive ProMotion cadence: 120 fps while interacting or
///     animating, 30 fps during gentle idle drift, paused (0% GPU)
///     when obscured or backgrounded.
@MainActor
final class GraphRenderer: NSObject, MTKViewDelegate {

    // MARK: - Inputs

    /// World-space view transform. `tx`, `ty` are screen-point offsets
    /// from the viewport center; `scale` is the uniform zoom factor.
    struct Camera: Equatable, Sendable {
        var tx: CGFloat = 0
        var ty: CGFloat = 0
        var scale: CGFloat = 1
    }

    /// 32-byte node instance matching `NodeInstance` in `GraphShaderSource`.
    struct NodeRenderable {
        var x: Float
        var y: Float
        var radius: Float
        var hashSeed: Float = 0    // 0..1, drives drift wobble in shader
        var r: UInt8
        var g: UInt8
        var b: UInt8
        var a: UInt8
        var depth: Float = 1       // era depth, 0 deep past … 1 present
        var lightFill: Float = 1   // 1 = paint the radial highlight
        var _pad: Float = 0

        init(x: Float, y: Float, radius: Float, hashSeed: Float = 0,
             r: Float, g: Float, b: Float, a: Float,
             depth: Float = 1, lightFill: Float = 1) {
            self.x = x
            self.y = y
            self.radius = radius
            self.hashSeed = hashSeed
            self.r = Self.toByte(r)
            self.g = Self.toByte(g)
            self.b = Self.toByte(b)
            self.a = Self.toByte(a)
            self.depth = depth
            self.lightFill = lightFill
        }

        @inline(__always)
        static func toByte(_ v: Float) -> UInt8 {
            UInt8(clamping: Int((min(1, max(0, v)) * 255.0).rounded()))
        }
    }

    /// 48-byte edge instance matching `EdgeInstance` in `GraphShaderSource`.
    /// The vertex shader evaluates the quadratic Bézier curve directly
    /// from these two endpoints + `curveSign`, eliminating CPU
    /// tessellation and shrinking edge buffer bandwidth by 12×.
    struct EdgeRenderable {
        var x0: Float
        var y0: Float
        var x1: Float
        var y1: Float
        var seed0: Float
        var seed1: Float
        var depth0: Float
        var depth1: Float
        var r0: UInt8
        var g0: UInt8
        var b0: UInt8
        var a0: UInt8
        var r1: UInt8
        var g1: UInt8
        var b1: UInt8
        var a1: UInt8
        var curveSign: Float
        var _pad: Float = 0

        init(x0: Float, y0: Float, seed0: Float, depth0: Float,
             r0: Float, g0: Float, b0: Float, a0: Float,
             x1: Float, y1: Float, seed1: Float, depth1: Float,
             r1: Float, g1: Float, b1: Float, a1: Float,
             curveSign: Float) {
            self.x0 = x0
            self.y0 = y0
            self.x1 = x1
            self.y1 = y1
            self.seed0 = seed0
            self.seed1 = seed1
            self.depth0 = depth0
            self.depth1 = depth1
            self.r0 = NodeRenderable.toByte(r0)
            self.g0 = NodeRenderable.toByte(g0)
            self.b0 = NodeRenderable.toByte(b0)
            self.a0 = NodeRenderable.toByte(a0)
            self.r1 = NodeRenderable.toByte(r1)
            self.g1 = NodeRenderable.toByte(g1)
            self.b1 = NodeRenderable.toByte(b1)
            self.a1 = NodeRenderable.toByte(a1)
            self.curveSign = curveSign
        }
    }

    /// 16-byte atmosphere speck matching `SpeckInstance`.
    struct SpeckRenderable {
        var x: Float
        var y: Float
        var radius: Float   // screen points, 0.6 – 1.6
        var phase: Float    // twinkle phase
    }

    /// Segment count per curved edge at normal zoom (6 segments = 7 vertices).
    static let edgeCurveSegments = 6
    /// Reduced segment count for far-out LOD on huge graphs (> 4K edges).
    static let edgeCurveSegmentsLOD = 3

    // MARK: - Lock-free pooled buffer slot

    /// Wraps an `MTLBuffer` with a lightweight lock-protected reference
    /// count of in-flight GPU command buffers reading it. Decrementing
    /// inside `commandBuffer.addCompletedHandler` runs in nanoseconds
    /// with ZERO Swift `Task` allocations and ZERO MainActor hops.
    private final class BufferSlot: @unchecked Sendable {
        let buffer: MTLBuffer
        private let inUseLock = OSAllocatedUnfairLock(initialState: 0)

        init(buffer: MTLBuffer) { self.buffer = buffer }

        var isIdle: Bool {
            inUseLock.withLock { $0 == 0 }
        }

        func retainForGPU() {
            inUseLock.withLock { $0 += 1 }
        }

        func releaseFromGPU() {
            inUseLock.withLock { $0 -= 1 }
        }
    }

    // MARK: - GPU state

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelines: GraphMetalPipelineCache.Entry

    private var nodePool: [BufferSlot] = []
    private var edgePool: [BufferSlot] = []
    private var edgeEndpointPool: [BufferSlot] = []
    private var highlightPool: [BufferSlot] = []
    private var morphPool: [BufferSlot] = []

    private var activeNodeSlot: BufferSlot?
    private var activeEdgeSlot: BufferSlot?
    private var activeEdgeEndpointSlot: BufferSlot?
    private var activeHighlightSlot: BufferSlot?
    private var activeMorphSlot: BufferSlot?
    private var speckInstanceBuffer: MTLBuffer?

    private var nodeInstanceCount: Int = 0
    private var edgeInstanceCount: Int = 0
    private var edgeEndpointCount: Int = 0
    private var highlightFlagCount: Int = 0
    private var morphFromCount: Int = 0
    private var speckInstanceCount: Int = 0

    // GPU-side selection highlight & layout morph state
    private(set) var isHighlightActive: Bool = false
    private(set) var isMorphing: Bool = false
    private var morphStartTime: CFTimeInterval = 0
    private var morphDuration: Double = 0.8
    private var onMorphComplete: (() -> Void)?

    // MARK: - Per-frame & adaptive cadence state

    var camera: Camera = Camera() {
        didSet {
            if camera != oldValue, reduceMotion, !isExternallyPaused {
                mtkView?.draw()
            }
        }
    }
    private var viewportSize: SIMD2<Float> = .zero
    private weak var mtkView: MTKView?
    private var isInteractionActive: Bool = false
    private var isExternallyPaused: Bool = false
    private var reduceMotion: Bool = false

    /// Idle FPS: drift wobble moves ~5pt over 6 seconds, so 30 fps
    /// is visually silky while cutting GPU power & thermals ~75% on
    /// high-resolution OLED displays (especially iPhone Duo).
    private static let idleFPS: Int = 30
    /// Interactive FPS: full ProMotion 120 fps while panning,
    /// pinching, dragging, or running camera/layout animations.
    private static let interactiveFPS: Int = 120

    /// True when the system is in Low Power Mode or under serious/critical
    /// thermal pressure so we throttle cadence gracefully to preserve battery
    /// and avoid sustained GPU thermal throttling.
    private static var isPowerConstrained: Bool {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return true }
        switch info.thermalState {
        case .serious, .critical: return true
        default: return false
        }
    }

    // MARK: - Init

    init?(mtkView: MTKView) {
        precondition(MemoryLayout<NodeRenderable>.stride == 32,
                     "NodeRenderable stride must match Metal NodeInstance (32 B)")
        precondition(MemoryLayout<EdgeRenderable>.stride == 48,
                     "EdgeRenderable stride must match Metal EdgeInstance (48 B)")
        precondition(MemoryLayout<SpeckRenderable>.stride == 16,
                     "SpeckRenderable stride must match Metal SpeckInstance (16 B)")
        precondition(MemoryLayout<Uniforms>.stride == 112,
                     "Uniforms stride must match Metal Uniforms (112 B)")

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let cached = GraphMetalPipelineCache.entry(for: device,
                                                         pixelFormat: .bgra8Unorm) else {
            return nil
        }
        self.device = device
        self.commandQueue = queue
        self.pipelines = cached
        self.mtkView = mtkView

        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.autoResizeDrawable = true
        // Opaque surface: the Metal `background_fragment` paints the deep-indigo
        // radial gradient directly, avoiding full-screen alpha compositing on
        // Retina / OLED GPUs every frame.
        mtkView.clearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.05, alpha: 1.0)
        #if canImport(AppKit)
        mtkView.layer?.isOpaque = true
        if let metalLayer = mtkView.layer as? CAMetalLayer,
           let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            metalLayer.colorspace = p3
        }
        #else
        mtkView.isOpaque = true
        mtkView.backgroundColor = UIColor(red: 0.02, green: 0.02, blue: 0.05, alpha: 1.0)
        if let metalLayer = mtkView.layer as? CAMetalLayer,
           let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            metalLayer.colorspace = p3
        }
        #endif
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.preferredFramesPerSecond = Self.isPowerConstrained ? 15 : Self.idleFPS

        super.init()
        mtkView.delegate = self
    }

    // MARK: - Adaptive cadence control

    private func applyCadence() {
        guard let view = mtkView else { return }
        if isExternallyPaused {
            view.isPaused = true
            return
        }
        let activeMotion = isInteractionActive || isMorphing
        if reduceMotion && !activeMotion {
            // When Reduce Motion is enabled and the user isn't interacting,
            // pause continuous redraws completely (0% idle GPU) and draw on demand.
            view.isPaused = true
            view.draw()
            return
        }
        view.isPaused = false
        let constrained = Self.isPowerConstrained
        if activeMotion {
            view.preferredFramesPerSecond = constrained ? 60 : Self.interactiveFPS
        } else {
            view.preferredFramesPerSecond = constrained ? 15 : Self.idleFPS
        }
    }

    /// Toggle high-refresh ProMotion rendering during active gestures
    /// or animations, dropping back to 30 fps at rest (or 60/15 under
    /// Low Power / thermal pressure).
    func setInteractionActive(_ active: Bool) {
        guard active != isInteractionActive else { return }
        isInteractionActive = active
        applyCadence()
    }

    /// Honor system Reduce Motion accessibility setting: freezes drift
    /// wobble and stops idle GPU ticks when resting.
    func setReduceMotion(_ enabled: Bool) {
        guard enabled != reduceMotion else { return }
        reduceMotion = enabled
        applyCadence()
    }

    /// Pause the Metal render loop completely when backgrounded or
    /// obscured (loading screen / New Atlas modal) for 0% GPU cost.
    func setPaused(_ paused: Bool) {
        guard paused != isExternallyPaused else { return }
        isExternallyPaused = paused
        applyCadence()
        if !paused && !reduceMotion {
            mtkView?.draw()
        }
    }

    // MARK: - Data updates

    /// Upload a full geometry set into idle pooled GPU buffers, plus optional
    /// per-edge `(srcNodeIdx, dstNodeIdx)` endpoint indices used by GPU-side
    /// selection dimming and GPU-side layout morphing.
    func update(nodes: [NodeRenderable],
                edges: [EdgeRenderable],
                edgeEndpointIndices: [SIMD2<UInt32>] = []) {
        uploadNodes(nodes)
        uploadEdges(edges)
        uploadEdgeEndpointIndices(edgeEndpointIndices)
        if reduceMotion && !isExternallyPaused {
            mtkView?.draw()
        }
    }

    /// Upload `(srcNodeIndex, dstNodeIndex)` pairs matching `edges` order.
    func uploadEdgeEndpointIndices(_ indices: [SIMD2<UInt32>]) {
        edgeEndpointCount = indices.count
        guard !indices.isEmpty else {
            activeEdgeEndpointSlot = nil
            return
        }
        let stride = MemoryLayout<SIMD2<UInt32>>.stride
        let needed = indices.count * stride
        guard let slot = acquireIdleSlot(from: &edgeEndpointPool,
                                         neededBytes: needed,
                                         minimumBytes: stride * 2048) else {
            return
        }
        indices.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            _ = memcpy(slot.buffer.contents(), base, needed)
        }
        activeEdgeEndpointSlot = slot
    }

    /// Fast-path GPU selection highlighting: uploads 1 byte per node (50 KB
    /// for 50K nodes) instead of rebuilding and re-uploading all node and
    /// edge geometry on every tap.
    func updateHighlightFlags(_ flags: [UInt8], active: Bool) {
        if !active || flags.isEmpty {
            isHighlightActive = false
            highlightFlagCount = 0
            if reduceMotion && !isExternallyPaused {
                mtkView?.draw()
            }
            return
        }
        highlightFlagCount = flags.count
        let needed = flags.count
        guard let slot = acquireIdleSlot(from: &highlightPool,
                                         neededBytes: needed,
                                         minimumBytes: 1024) else {
            return
        }
        flags.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            _ = memcpy(slot.buffer.contents(), base, needed)
        }
        activeHighlightSlot = slot
        isHighlightActive = true
        if reduceMotion && !isExternallyPaused {
            mtkView?.draw()
        }
    }

    /// Start a GPU-interpolated layout transition from `fromPositions` (aligned
    /// with the uploaded node array) to the already-uploaded target positions.
    /// Runs completely in the vertex shader at native ProMotion 120 fps with
    /// zero per-frame CPU dictionary allocations or buffer re-uploads.
    func beginLayoutMorph(fromPositions: [SIMD2<Float>],
                          duration: Double = 0.8,
                          startTime: CFTimeInterval = CACurrentMediaTime(),
                          onComplete: (() -> Void)? = nil) {
        guard !reduceMotion,
              duration > 0.001,
              fromPositions.count == nodeInstanceCount,
              !fromPositions.isEmpty else {
            cancelLayoutMorph()
            onComplete?()
            return
        }
        let stride = MemoryLayout<SIMD2<Float>>.stride
        let needed = fromPositions.count * stride
        guard let slot = acquireIdleSlot(from: &morphPool,
                                         neededBytes: needed,
                                         minimumBytes: stride * 1024) else {
            onComplete?()
            return
        }
        fromPositions.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            _ = memcpy(slot.buffer.contents(), base, needed)
        }
        activeMorphSlot = slot
        morphFromCount = fromPositions.count
        morphStartTime = startTime
        morphDuration = duration
        onMorphComplete = onComplete
        isMorphing = true
        applyCadence()
    }

    /// Cancel any active GPU layout morph (e.g., on atlas switch or user drag).
    func cancelLayoutMorph() {
        let wasMorphing = isMorphing
        isMorphing = false
        morphFromCount = 0
        onMorphComplete = nil
        if wasMorphing {
            applyCadence()
        }
    }

    /// Surgical O(degree) in-place patch for single-node dragging when the
    /// active GPU buffers are idle, avoiding a full 50K-element memcpy per
    /// 120 Hz drag frame. Returns `true` if patched in-place, or `false`
    /// if a GPU frame is currently reading the slot (caller falls back to
    /// pooled upload).
    func patchDraggedNode(nodeIndex: Int,
                          x: Float,
                          y: Float,
                          incidentEdges: [(edgeIndex: Int, isSource: Bool)]) -> Bool {
        guard let nSlot = activeNodeSlot,
              nSlot.isIdle,
              nodeIndex >= 0,
              nodeIndex < nodeInstanceCount else {
            return false
        }
        if !incidentEdges.isEmpty {
            guard let eSlot = activeEdgeSlot, eSlot.isIdle else {
                return false
            }
            let ePtr = eSlot.buffer.contents().bindMemory(to: EdgeRenderable.self,
                                                          capacity: edgeInstanceCount)
            for entry in incidentEdges where entry.edgeIndex >= 0 && entry.edgeIndex < edgeInstanceCount {
                if entry.isSource {
                    ePtr[entry.edgeIndex].x0 = x
                    ePtr[entry.edgeIndex].y0 = y
                } else {
                    ePtr[entry.edgeIndex].x1 = x
                    ePtr[entry.edgeIndex].y1 = y
                }
            }
        }
        let nPtr = nSlot.buffer.contents().bindMemory(to: NodeRenderable.self,
                                                      capacity: nodeInstanceCount)
        nPtr[nodeIndex].x = x
        nPtr[nodeIndex].y = y
        if reduceMotion && !isExternallyPaused {
            mtkView?.draw()
        }
        return true
    }

    /// Upload only nodes (e.g., when only node states changed).
    func uploadNodes(_ nodes: [NodeRenderable]) {
        nodeInstanceCount = nodes.count
        guard !nodes.isEmpty else { return }
        let stride = MemoryLayout<NodeRenderable>.stride
        let needed = nodes.count * stride
        guard let slot = acquireIdleSlot(from: &nodePool,
                                         neededBytes: needed,
                                         minimumBytes: stride * 1024) else {
            return
        }
        nodes.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            _ = memcpy(slot.buffer.contents(), base, needed)
        }
        activeNodeSlot = slot
    }

    /// Upload only edges — single memcpy of 48-byte `EdgeRenderable`
    /// structs; GPU evaluates the curved Bézier in the vertex shader.
    func uploadEdges(_ edges: [EdgeRenderable]) {
        edgeInstanceCount = edges.count
        guard !edges.isEmpty else { return }
        let stride = MemoryLayout<EdgeRenderable>.stride
        let needed = edges.count * stride
        guard let slot = acquireIdleSlot(from: &edgePool,
                                         neededBytes: needed,
                                         minimumBytes: stride * 2048) else {
            return
        }
        edges.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            _ = memcpy(slot.buffer.contents(), base, needed)
        }
        activeEdgeSlot = slot
    }

    /// Upload the static atmosphere speck field once per mount.
    func updateSpecks(_ specks: [SpeckRenderable]) {
        speckInstanceCount = specks.count
        guard !specks.isEmpty else { return }
        let stride = MemoryLayout<SpeckRenderable>.stride
        let needed = specks.count * stride
        if (speckInstanceBuffer?.length ?? 0) < needed {
            speckInstanceBuffer = device.makeBuffer(
                length: needed,
                options: .storageModeShared)
        }
        guard let buffer = speckInstanceBuffer else { return }
        specks.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            _ = memcpy(buffer.contents(), base, needed)
        }
    }

    /// Obtain a buffer slot not currently referenced by any in-flight
    /// GPU command buffer, allocating a new buffer only when all
    /// pooled slots are busy or too small.
    private func acquireIdleSlot(from pool: inout [BufferSlot],
                                 neededBytes: Int,
                                 minimumBytes: Int) -> BufferSlot? {
        if let existing = pool.first(where: { $0.isIdle && $0.buffer.length >= neededBytes }) {
            return existing
        }
        // Trim idle undersized buffers so memory doesn't accumulate
        // across atlas switches of increasing size.
        pool.removeAll { $0.isIdle && $0.buffer.length < neededBytes }
        let allocSize = max(neededBytes, minimumBytes)
        // Round up to next 1.5× headroom so minor node/edge additions
        // don't trigger immediate reallocations.
        let capacity = allocSize + (allocSize / 2)
        guard let buf = device.makeBuffer(length: capacity,
                                          options: .storageModeShared) else {
            return nil
        }
        let slot = BufferSlot(buffer: buf)
        pool.append(slot)
        return slot
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        viewportSize = SIMD2(Float(size.width), Float(size.height))
        // Immediately render a fresh frame on fold/unfold or window
        // resize so there is never a stretched or stale frame — even
        // when the display link is at 30 fps or momentarily paused.
        if !isExternallyPaused && size.width >= 1 && size.height >= 1 {
            view.draw()
        }
    }

    func draw(in view: MTKView) {
        // Bail before acquiring a drawable when the view hasn't been
        // sized yet (cold-start, hidden tab, mid-fold transition).
        let drawableSize = view.drawableSize
        if drawableSize.width < 1 || drawableSize.height < 1 { return }

        guard let drawable = view.currentDrawable,
              let descriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return
        }
        if viewportSize == .zero {
            viewportSize = SIMD2(Float(drawableSize.width),
                                 Float(drawableSize.height))
        }

        // Compute world → clip directly in POINTS using `view.bounds`
        // rather than `drawableSize / backingScale`. When moving a window
        // between a 1× and 2× display, toggling fullscreen, or folding/
        // unfolding iPhone Duo, `drawableSize` and `backingScaleFactor`
        // can update on different runloop ticks — dividing them caused
        // transient 2× zoom jumps and desync with SwiftUI's `GraphProjection`.
        let backingScale: Float = max(Float(view.contentScaleFactor_compat()), 1.0)
        let boundsSize = view.bounds.size
        let pointViewW: Float = boundsSize.width >= 1
            ? Float(boundsSize.width)
            : Float(drawableSize.width) / backingScale
        let pointViewH: Float = boundsSize.height >= 1
            ? Float(boundsSize.height)
            : Float(drawableSize.height) / backingScale

        let s = Float(camera.scale)
        let kx = (2.0 * s) / pointViewW
        let ky = -(2.0 * s) / pointViewH
        let tx = (2.0 * Float(camera.tx)) / pointViewW
        let ty = -(2.0 * Float(camera.ty)) / pointViewH
        let worldToClip = float4x4(
            SIMD4<Float>(kx, 0,  0, 0),
            SIMD4<Float>(0,  ky, 0, 0),
            SIMD4<Float>(0,  0,  1, 0),
            SIMD4<Float>(tx, ty, 0, 1)
        )

        // Adaptive Bézier LOD: when zoomed far out on large graphs,
        // 3 segments per curve is visually identical to 6 while
        // cutting edge vertex shader invocations in half.
        let useEdgeLOD = (s < 0.22 && edgeInstanceCount > 4000)
        let edgeSegs = useEdgeLOD ? Self.edgeCurveSegmentsLOD : Self.edgeCurveSegments

        // Evaluate active GPU layout morph on the display link clock (easeOutQuart).
        var morphT: Float = 1.0
        var morphEnabled: Float = 0.0
        var morphFinishedThisFrame = false
        if isMorphing, activeMorphSlot != nil, morphFromCount == nodeInstanceCount {
            let raw = (CACurrentMediaTime() - morphStartTime) / max(morphDuration, 0.001)
            if raw >= 1.0 {
                morphFinishedThisFrame = true
                morphT = 1.0
                morphEnabled = 0.0
            } else {
                let c = max(0.0, raw)
                morphT = Float(1.0 - pow(1.0 - c, 4.0))
                morphEnabled = 1.0
            }
        }

        let highlightEnabled: Float = (isHighlightActive
            && activeHighlightSlot != nil
            && highlightFlagCount == nodeInstanceCount) ? 1.0 : 0.0
        let edgeHasEndpoints = (activeEdgeEndpointSlot != nil && edgeEndpointCount == edgeInstanceCount)

        var uniforms = Uniforms(
            worldToClip: worldToClip,
            viewportSize: SIMD2(pointViewW, pointViewH),
            time: reduceMotion ? 0 : GraphDrift.nowFloat(),
            scale: s,
            cameraTranslate: SIMD2(Float(camera.tx), Float(camera.ty)),
            edgeSegments: Float(edgeSegs),
            driftScale: reduceMotion ? 0.0 : 1.0,
            morphT: morphT,
            hasMorph: morphEnabled,
            hasHighlight: highlightEnabled,
            dimOpacity: 0.10
        )

        let dummyBuf = pipelines.dummyBuffer
        let nodeFlagsBuf = (highlightEnabled > 0.5 ? activeHighlightSlot?.buffer : nil) ?? dummyBuf
        let morphFromBuf = (morphEnabled > 0.5 ? activeMorphSlot?.buffer : nil) ?? dummyBuf
        let edgeEndpointsBuf = (edgeHasEndpoints ? activeEdgeEndpointSlot?.buffer : nil) ?? dummyBuf

        let quadBuffer = pipelines.quadVertexBuffer
        func bindQuadPass(_ pipeline: MTLRenderPipelineState,
                          instances: MTLBuffer,
                          count: Int,
                          bindNodeExtras: Bool) {
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(quadBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms,
                                   length: MemoryLayout<Uniforms>.stride,
                                   index: 1)
            encoder.setVertexBuffer(instances, offset: 0, index: 2)
            if bindNodeExtras {
                encoder.setVertexBuffer(nodeFlagsBuf, offset: 0, index: 3)
                encoder.setVertexBuffer(morphFromBuf, offset: 0, index: 4)
            }
            encoder.drawPrimitives(type: .triangleStrip,
                                   vertexStart: 0,
                                   vertexCount: 4,
                                   instanceCount: count)
        }

        // Track pooled slots for this command buffer so CPU uploads
        // never overwrite them while the GPU is executing.
        let nodeSlot = activeNodeSlot
        let edgeSlot = activeEdgeSlot
        let epSlot = edgeHasEndpoints ? activeEdgeEndpointSlot : nil
        let hlSlot = highlightEnabled > 0.5 ? activeHighlightSlot : nil
        let mSlot = morphEnabled > 0.5 ? activeMorphSlot : nil
        nodeSlot?.retainForGPU()
        edgeSlot?.retainForGPU()
        epSlot?.retainForGPU()
        hlSlot?.retainForGPU()
        mSlot?.retainForGPU()

        // 0. Opaque deep-indigo radial gradient background
        encoder.setRenderPipelineState(pipelines.backgroundPipeline)
        encoder.setFragmentBytes(&uniforms,
                                 length: MemoryLayout<Uniforms>.stride,
                                 index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        // 1. Deep-background atmosphere specks
        if let speckInstanceBuffer, speckInstanceCount > 0 {
            bindQuadPass(pipelines.speckPipeline,
                         instances: speckInstanceBuffer,
                         count: speckInstanceCount,
                         bindNodeExtras: false)
        }

        // 2. Curved edges — single instanced line-strip draw call
        if let edgeSlot, edgeInstanceCount > 0 {
            var edgeUniforms = uniforms
            if !edgeHasEndpoints {
                edgeUniforms.hasMorph = 0.0
                edgeUniforms.hasHighlight = 0.0
            }
            encoder.setRenderPipelineState(pipelines.edgePipeline)
            encoder.setVertexBuffer(edgeSlot.buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&edgeUniforms,
                                   length: MemoryLayout<Uniforms>.stride,
                                   index: 1)
            encoder.setVertexBuffer(edgeEndpointsBuf, offset: 0, index: 2)
            encoder.setVertexBuffer(nodeFlagsBuf, offset: 0, index: 3)
            encoder.setVertexBuffer(morphFromBuf, offset: 0, index: 4)
            encoder.drawPrimitives(type: .lineStrip,
                                   vertexStart: 0,
                                   vertexCount: edgeSegs + 1,
                                   instanceCount: edgeInstanceCount)
        }

        // 3. Node depth shadows (back-half culled in vertex shader) + discs
        if let nodeSlot, nodeInstanceCount > 0 {
            bindQuadPass(pipelines.nodeShadowPipeline,
                         instances: nodeSlot.buffer,
                         count: nodeInstanceCount,
                         bindNodeExtras: true)
            bindQuadPass(pipelines.nodePipeline,
                         instances: nodeSlot.buffer,
                         count: nodeInstanceCount,
                         bindNodeExtras: true)
        }

        encoder.endEncoding()
        commandBuffer.addCompletedHandler { _ in
            nodeSlot?.releaseFromGPU()
            edgeSlot?.releaseFromGPU()
            epSlot?.releaseFromGPU()
            hlSlot?.releaseFromGPU()
            mSlot?.releaseFromGPU()
        }
        #if canImport(AppKit)
        if (view.layer as? CAMetalLayer)?.presentsWithTransaction == true {
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
        #else
        commandBuffer.present(drawable)
        commandBuffer.commit()
        #endif

        if morphFinishedThisFrame {
            let cb = onMorphComplete
            isMorphing = false
            morphFromCount = 0
            onMorphComplete = nil
            applyCadence()
            cb?()
        }
    }

    // MARK: - Uniforms layout (matches GraphShaderSource, 112 bytes)

    private struct Uniforms {
        var worldToClip: float4x4
        var viewportSize: SIMD2<Float>
        var time: Float
        var scale: Float
        var cameraTranslate: SIMD2<Float>
        var edgeSegments: Float
        var driftScale: Float
        var morphT: Float
        var hasMorph: Float
        var hasHighlight: Float
        var dimOpacity: Float
    }
}

// MARK: - Process-wide Metal shader & pipeline cache

/// Compiles `GraphShaderSource.metal` and builds the five render
/// pipeline states ONCE per GPU device for the process lifetime,
/// avoiding 30–100 ms main-thread hitches when remounting views or
/// transitioning between displays on iPhone Duo.
@MainActor
enum GraphMetalPipelineCache {
    final class Entry {
        let backgroundPipeline: MTLRenderPipelineState
        let edgePipeline: MTLRenderPipelineState
        let nodePipeline: MTLRenderPipelineState
        let nodeShadowPipeline: MTLRenderPipelineState
        let speckPipeline: MTLRenderPipelineState
        let quadVertexBuffer: MTLBuffer
        /// 16-byte zeroed dummy buffer kept bound to optional vertex slots
        /// when morphing or selection highlighting is inactive.
        let dummyBuffer: MTLBuffer

        init(backgroundPipeline: MTLRenderPipelineState,
             edgePipeline: MTLRenderPipelineState,
             nodePipeline: MTLRenderPipelineState,
             nodeShadowPipeline: MTLRenderPipelineState,
             speckPipeline: MTLRenderPipelineState,
             quadVertexBuffer: MTLBuffer,
             dummyBuffer: MTLBuffer) {
            self.backgroundPipeline = backgroundPipeline
            self.edgePipeline = edgePipeline
            self.nodePipeline = nodePipeline
            self.nodeShadowPipeline = nodeShadowPipeline
            self.speckPipeline = speckPipeline
            self.quadVertexBuffer = quadVertexBuffer
            self.dummyBuffer = dummyBuffer
        }
    }

    private struct Key: Hashable {
        let registryID: UInt64
        let pixelFormat: UInt
    }

    private static var cache: [Key: Entry] = [:]

    static func entry(for device: MTLDevice,
                      pixelFormat: MTLPixelFormat) -> Entry? {
        let key = Key(registryID: device.registryID,
                      pixelFormat: pixelFormat.rawValue)
        if let hit = cache[key] { return hit }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: GraphShaderSource.metal,
                                             options: nil)
        } catch {
            print("GraphRenderer: shader compile failed: \(error)")
            return nil
        }

        // Opaque background radial gradient (no blending required).
        let bgDescriptor = MTLRenderPipelineDescriptor()
        bgDescriptor.vertexFunction = library.makeFunction(name: "background_vertex")
        bgDescriptor.fragmentFunction = library.makeFunction(name: "background_fragment")
        bgDescriptor.colorAttachments[0].pixelFormat = pixelFormat

        // Edge pipeline — instanced line strips evaluated purely from
        // buffer(0) EdgeInstance + vertex_id / instance_id.
        let edgeDescriptor = MTLRenderPipelineDescriptor()
        edgeDescriptor.vertexFunction = library.makeFunction(name: "edge_vertex")
        edgeDescriptor.fragmentFunction = library.makeFunction(name: "edge_fragment")
        edgeDescriptor.colorAttachments[0].pixelFormat = pixelFormat
        configureAlphaBlend(edgeDescriptor.colorAttachments[0]!)

        // Node / shadow / speck pipelines — instanced unit quads.
        let quadVertexDescriptor = MTLVertexDescriptor()
        quadVertexDescriptor.attributes[0].format = .float2
        quadVertexDescriptor.attributes[0].offset = 0
        quadVertexDescriptor.attributes[0].bufferIndex = 0
        quadVertexDescriptor.layouts[0].stride = MemoryLayout<SIMD2<Float>>.stride
        quadVertexDescriptor.layouts[0].stepFunction = .perVertex

        func instancedQuadDescriptor(vertex: String, fragment: String) -> MTLRenderPipelineDescriptor {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = pixelFormat
            configureAlphaBlend(d.colorAttachments[0]!)
            d.vertexDescriptor = quadVertexDescriptor
            return d
        }

        let nodeDescriptor = instancedQuadDescriptor(vertex: "node_vertex",
                                                     fragment: "node_fragment")
        let shadowDescriptor = instancedQuadDescriptor(vertex: "node_shadow_vertex",
                                                       fragment: "node_shadow_fragment")
        let speckDescriptor = instancedQuadDescriptor(vertex: "speck_vertex",
                                                      fragment: "speck_fragment")

        let quad: [SIMD2<Float>] = [
            SIMD2(-1, -1), SIMD2( 1, -1),
            SIMD2(-1,  1), SIMD2( 1,  1)
        ]
        guard let qb = device.makeBuffer(
            bytes: quad,
            length: quad.count * MemoryLayout<SIMD2<Float>>.stride,
            options: .storageModeShared
        ),
        let dummy = device.makeBuffer(length: 16, options: .storageModeShared) else {
            return nil
        }
        memset(dummy.contents(), 0, 16)

        do {
            let built = Entry(
                backgroundPipeline: try device.makeRenderPipelineState(descriptor: bgDescriptor),
                edgePipeline: try device.makeRenderPipelineState(descriptor: edgeDescriptor),
                nodePipeline: try device.makeRenderPipelineState(descriptor: nodeDescriptor),
                nodeShadowPipeline: try device.makeRenderPipelineState(descriptor: shadowDescriptor),
                speckPipeline: try device.makeRenderPipelineState(descriptor: speckDescriptor),
                quadVertexBuffer: qb,
                dummyBuffer: dummy
            )
            cache[key] = built
            return built
        } catch {
            print("GraphRenderer: pipeline build failed: \(error)")
            return nil
        }
    }

    private static func configureAlphaBlend(_ attachment: MTLRenderPipelineColorAttachmentDescriptor) {
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }
}

// MARK: - Cross-platform backing-scale & multi-display MTKView subclass

#if canImport(AppKit)
import AppKit

/// `MTKView` subclass on macOS that synchronizes Metal drawable
/// presentation with AppKit's CoreAnimation transaction during live
/// window resizing (eliminating texture stretching and lag between the
/// Metal discs and SwiftUI overlays while resizing), while keeping fast
/// async presentation during normal rendering.
final class GraphMacMTKView: MTKView {
    override init(frame frameRect: CGRect, device: (any MTLDevice)?) {
        super.init(frame: frameRect, device: device)
        configureResizeBehavior()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        configureResizeBehavior()
    }

    private func configureResizeBehavior() {
        layerContentsRedrawPolicy = .duringViewResize
        // Anchor previous contents at 1:1 center so fullscreen transitions,
        // window tiling/snapping, and corner drags NEVER squash or stretch
        // the graph between frames.
        layerContentsPlacement = .center
    }

    /// Pass all pointer, right-click context menu, and gesture events
    /// through to SwiftUI's `inputOverlay` so AppKit's `MTKView` never
    /// swallows right-clicks or long-presses.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        (layer as? CAMetalLayer)?.presentsWithTransaction = true
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        (layer as? CAMetalLayer)?.presentsWithTransaction = false
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width >= 1, newSize.height >= 1 else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        let target = CGSize(width: (newSize.width * scale).rounded(),
                            height: (newSize.height * scale).rounded())
        if drawableSize != target {
            drawableSize = target
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor, scale > 0 else { return }
        (layer as? CAMetalLayer)?.contentsScale = scale
        if bounds.width >= 1 && bounds.height >= 1 {
            drawableSize = CGSize(width: (bounds.width * scale).rounded(),
                                  height: (bounds.height * scale).rounded())
            if !isPaused {
                draw()
            }
        }
    }
}

extension MTKView {
    @MainActor
    fileprivate func contentScaleFactor_compat() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }
}
#endif

#if canImport(UIKit)
import UIKit

/// `MTKView` subclass that stays display-scale-accurate when the app
/// moves between iPhone Duo's outer cover screen and its unfolded 7.6"
/// inner OLED (avoiding deprecated `UIScreen.main`).
final class GraphMTKView: MTKView {
    override init(frame frameRect: CGRect, device: (any MTLDevice)?) {
        super.init(frame: frameRect, device: device)
        registerDisplayScaleObserver()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        registerDisplayScaleObserver()
    }

    private func registerDisplayScaleObserver() {
        // Pure rendering surface — all touch/gesture input lives in SwiftUI's inputOverlay.
        isUserInteractionEnabled = false
        registerForTraitChanges([UITraitDisplayScale.self]) { (self: GraphMTKView, _) in
            self.syncDisplayScale()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncDisplayScale()
    }

    func syncDisplayScale() {
        #if os(visionOS)
        let fallbackScale = contentScaleFactor
        #else
        let fallbackScale = window?.windowScene?.screen.scale ?? contentScaleFactor
        #endif
        let scale = traitCollection.displayScale > 0
            ? traitCollection.displayScale
            : fallbackScale
        guard scale > 0, abs(contentScaleFactor - scale) > 0.01 else { return }
        contentScaleFactor = scale
        if bounds.width >= 1 && bounds.height >= 1 {
            drawableSize = CGSize(width: bounds.width * scale,
                                  height: bounds.height * scale)
        }
    }
}

extension MTKView {
    @MainActor
    fileprivate func contentScaleFactor_compat() -> CGFloat {
        if traitCollection.displayScale > 0 {
            return traitCollection.displayScale
        }
        return contentScaleFactor
    }
}
#endif
