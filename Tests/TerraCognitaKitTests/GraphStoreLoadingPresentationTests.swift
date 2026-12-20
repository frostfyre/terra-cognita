import Testing
import Foundation
@testable import TerraCognitaKit

/// Lifecycle tests for the loading-presentation API on `GraphStore` —
/// the surface that drives whether the cold-start splash / glyph is
/// up, when it dismisses, and whether atlas switches re-mount it.
///
/// Two invariants this suite locks down (both shipped in 2026-06-07
/// commits and previously had zero coverage):
///   1. The splash is visible for a minimum of 3 s on cold start —
///      `finishLoadingPresentation()` honors the floor by deferring
///      its dismissal when the canvas settles early.
///   2. The splash is a cold-start-only moment — after the first
///      dismissal, `startLoadingPresentation()` becomes a no-op so
///      atlas switches / mid-session reloads don't re-mount it.
@MainActor
@Suite("GraphStore loading presentation")
struct GraphStoreLoadingPresentationTests {

    @Test("init seeds a non-nil loadingCaption (splash mounts on first frame)")
    func captionPresentAtConstruction() {
        let store = GraphStore()
        #expect(store.loadingCaption != nil,
                "construction must set a caption so the LoadingScreen is the first thing visible — no white-flash gap")
    }

    @Test("startLoadingPresentation is idempotent before cold-start completes")
    func startIdempotencyDuringColdStart() {
        let store = GraphStore()
        store.startLoadingPresentation()
        #expect(store.loadingCaption != nil)
        // Calling again must not crash and must leave the caption set.
        store.startLoadingPresentation()
        #expect(store.loadingCaption != nil)
    }

    @Test("default cold-start splash floor is snappy (1.2 s)")
    func defaultFloorIsSnappy() {
        #expect(GraphStore.defaultMinimumLoadingDuration == 1.2)
    }

    @Test("finishLoadingPresentation honors the floor, then clears, then gates further starts")
    func coldStartFloorThenGating() async throws {
        let store = GraphStore()
        // Use a short injected floor so the suite stays fast while testing
        // the exact deferral and post-cold-start gating mechanics.
        store.minimumLoadingDuration = 0.25
        #expect(store.loadingCaption != nil)

        // Finish is called immediately — the canvas settled before the
        // floor. The dismissal must be deferred, not run immediately.
        store.finishLoadingPresentation()
        try await Task.sleep(for: .milliseconds(80))
        #expect(store.loadingCaption != nil,
                "fade should not have started 80 ms in — floor is 250 ms")

        // Wait the rest of the floor plus a brief MainActor scheduling window
        // (cold simulator boots run 100+ tests concurrently on @MainActor).
        try await Task.sleep(for: .milliseconds(250))
        for _ in 0..<20 where store.loadingCaption != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.loadingCaption == nil,
                "caption should be cleared after the floor elapses")

        // Cold-start has completed — any subsequent start (atlas
        // switch) must be a no-op so the splash never re-mounts.
        store.startLoadingPresentation()
        #expect(store.loadingCaption == nil,
                "post-cold-start startLoadingPresentation must not re-mount the splash")
    }
}
