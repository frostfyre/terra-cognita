import SwiftUI

/// Pre-filtered hero-image node descriptor built once per graph/layout
/// mutation so `GraphHeroImagesOverlay` never scans the full node table
/// at display refresh rate (and mounts nothing at all when an atlas has
/// zero `hero:` attributes).
struct HeroNodeCandidate: Identifiable {
    let id: String
    let heroName: String
    let filePath: String?
    let world: CGPoint
    let depth: Double
    let worldRadius: CGFloat
    let seed: Float
}

/// Hero-image discs for the Metal renderer. When zoomed past 1.3×,
/// nodes with a `hero:` attribute swap their flat GPU disc for the
/// image, clipped to the node circle and drift-synced to the wobbling
/// disc underneath.
struct GraphHeroImagesOverlay: View {
    let renderData: GraphRenderData
    let dataRevision: Int
    let writableAtlasURL: URL?
    let projection: GraphProjection
    let isInteractive: Bool
    let isPaused: Bool
    var reduceMotion: Bool = false

    /// Below this zoom level the flat GPU fills stand alone; above
    /// it, hero discs mount. Matches `GraphCanvasView`.
    private let zoomThreshold: CGFloat = 1.3

    @State private var heroImages: [String: Image] = [:]
    @State private var loadsInFlight: Set<String> = []

    var body: some View {
        let _ = dataRevision
        if !renderData.heroCandidates.isEmpty && projection.camera.scale > zoomThreshold && !isPaused {
            let pauseTimeline = isPaused || (reduceMotion && !isInteractive)
            let interval: TimeInterval? = isInteractive ? nil : (1.0 / 30.0)
            TimelineView(.animation(minimumInterval: interval, paused: pauseTimeline)) { _ in
                let t = reduceMotion ? 0.0 : GraphDrift.now()
                let morph = renderData.activeMorph
                let now = morph != nil ? CACurrentMediaTime() : 0
                ZStack(alignment: .topLeading) {
                    ForEach(visibleHeroNodes(morph: morph, now: now)) { hit in
                        let drift = reduceMotion ? .zero : GraphDrift.offset(seed: hit.seed, time: t)
                        ZStack {
                            if let image = heroImages[hit.id] {
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: hit.radius * 2,
                                           height: hit.radius * 2)
                                    .clipShape(Circle())
                                    .opacity(hit.opacity)
                            }
                        }
                        .position(x: hit.screen.x + drift.x,
                                  y: hit.screen.y + drift.y)
                        .allowsHitTesting(false)
                        .onAppear { triggerLoadIfNeeded(for: hit.candidate) }
                    }
                }
            }
        }
    }

    private struct HeroHit: Identifiable {
        let candidate: HeroNodeCandidate
        let screen: CGPoint
        let radius: CGFloat
        let opacity: Double
        var id: String { candidate.id }
        var seed: Float { candidate.seed }
    }

    private func visibleHeroNodes(morph: LayoutMorphState?,
                                  now: CFTimeInterval) -> [HeroHit] {
        let candidates = renderData.heroCandidates
        let viewSize = projection.viewSize
        var out: [HeroHit] = []
        out.reserveCapacity(min(candidates.count, 32))
        for c in candidates {
            let world = morph?.currentWorld(for: c.id, target: c.world, now: now) ?? c.world
            let screen = projection.screenPoint(world: world, depth: c.depth)
            if screen.x < -64 || screen.x > viewSize.width + 64
                || screen.y < -64 || screen.y > viewSize.height + 64 {
                continue
            }
            let radius = projection.screenRadius(
                worldRadius: c.worldRadius, depth: c.depth)
            out.append(HeroHit(candidate: c,
                               screen: screen,
                               radius: radius,
                               opacity: 0.55 + 0.45 * c.depth))
        }
        return out
    }

    private func triggerLoadIfNeeded(for candidate: HeroNodeCandidate) {
        guard heroImages[candidate.id] == nil,
              !loadsInFlight.contains(candidate.id),
              !candidate.heroName.isEmpty,
              let path = candidate.filePath else { return }
        loadsInFlight.insert(candidate.id)
        let nodeID = candidate.id
        let hero = candidate.heroName
        let nodeDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let atlas = writableAtlasURL
        Task.detached(priority: .utility) {
            let image = await HeroImageLoader.load(named: hero, near: nodeDir, atlas: atlas)
            await MainActor.run {
                if let image { heroImages[nodeID] = image }
                loadsInFlight.remove(nodeID)
            }
        }
    }
}
