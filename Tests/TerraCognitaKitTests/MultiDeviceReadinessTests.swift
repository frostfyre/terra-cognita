import Testing
import Foundation
import CoreGraphics
import SwiftUI
@testable import TerraCognitaKit

@Suite("Multi-device & foldable readiness")
struct MultiDeviceReadinessTests {

    @Test("LayoutPersistence isolates per-atlas snapshots and falls back to legacy layout.json")
    func perAtlasLayoutPersistenceIsolationAndMigration() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("tc-layout-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let atlasAURL = URL(fileURLWithPath: "/Users/test/AtlasA")
        let atlasBURL = URL(fileURLWithPath: "/Users/test/AtlasB")

        var legacy = PersistedLayout()
        legacy.positions = ["totoro": .init(CGPoint(x: 12, y: 34))]
        legacy.scale = 1.25
        LayoutPersistence.save(legacy, for: nil, in: tempDir)

        // Before an atlas writes its own scoped snapshot, loading falls back to legacy layout.json.
        let migrated = LayoutPersistence.load(for: atlasAURL, in: tempDir)
        #expect(migrated == legacy)

        // Saving two distinct atlases (side-by-side windows on iPadOS, visionOS, or iPhone Duo)
        // must keep each atlas's positions, camera, and hop depth independent.
        var atlasA = PersistedLayout()
        atlasA.positions = ["node-a": .init(CGPoint(x: 100, y: -50))]
        atlasA.scale = 0.8
        atlasA.highlightDepth = 3
        LayoutPersistence.save(atlasA, for: atlasAURL, in: tempDir)

        var atlasB = PersistedLayout()
        atlasB.positions = ["node-b": .init(CGPoint(x: -220, y: 410))]
        atlasB.scale = 2.1
        atlasB.highlightDepth = 1
        LayoutPersistence.save(atlasB, for: atlasBURL, in: tempDir)

        #expect(LayoutPersistence.load(for: atlasAURL, in: tempDir) == atlasA)
        #expect(LayoutPersistence.load(for: atlasBURL, in: tempDir) == atlasB)
    }

    @MainActor
    @Test("DuoAdaptiveWorkspace bindings migrate cleanly across fold/unfold without stale sheet dismissal clobbering")
    func inspectorBindingsAcrossFoldAndUnfold() {
        var visible = true
        let baseBinding = Binding<Bool>(
            get: { visible },
            set: { visible = $0 }
        )

        // 1. Closed iPhone Duo outer screen (compact -> useSheet = true).
        let closedSheet = DuoAdaptiveWorkspace<EmptyView, EmptyView>.sheetBinding(isPresented: baseBinding, useSheet: true)
        let closedPanel = DuoAdaptiveWorkspace<EmptyView, EmptyView>.panelBinding(isPresented: baseBinding, useSheet: true)
        #expect(closedSheet.wrappedValue == true)
        #expect(closedPanel.wrappedValue == false)

        // 2. Unfold or widen Split View (regular x regular -> useSheet = false).
        let openSheet = DuoAdaptiveWorkspace<EmptyView, EmptyView>.sheetBinding(isPresented: baseBinding, useSheet: false)
        let openPanel = DuoAdaptiveWorkspace<EmptyView, EmptyView>.panelBinding(isPresented: baseBinding, useSheet: false)
        #expect(openSheet.wrappedValue == false)
        #expect(openPanel.wrappedValue == true)

        // 3. Stale async sheet-dismissal callback from UIKit arriving after unfold must NOT close the side panel.
        openSheet.wrappedValue = false
        #expect(visible == true)
        #expect(openPanel.wrappedValue == true)

        // 4. User explicitly closes the side panel -> state clears.
        openPanel.wrappedValue = false
        #expect(visible == false)
    }

    @MainActor
    @Test("DuoLayoutGeometry nudges radial wheels clear of iOS 27.1 occlusion & fold division regions")
    func duoRadialAvoidsOcclusionAndCrease() {
        let wheelRadius: CGFloat = 86 + 56 * 0.5 + 10 // 124 pt

        // 1. iPhone Duo outer screen (466x678) with upper-right camera + vertical clock occlusion.
        let duoOuter = CGSize(width: 466, height: 678)
        let cameraStack = CGRect(x: 384, y: 0, width: 82, height: 220)
        let outerGeo = DuoLayoutGeometry(
            divisionRect: nil,
            occlusionRects: [cameraStack],
            posture: .closed
        )
        let nearCutout = outerGeo.clampRadialCenter(
            CGPoint(x: 390, y: 180),
            wheelRadius: wheelRadius,
            in: duoOuter,
            safeArea: EdgeInsets()
        )
        let outerWheelBox = CGRect(
            x: nearCutout.x - wheelRadius,
            y: nearCutout.y - wheelRadius,
            width: wheelRadius * 2,
            height: wheelRadius * 2
        )
        #expect(!outerWheelBox.intersects(cameraStack))

        // 2. iPhone Duo inner screen (951x669) in partially folded posture with center crease.
        let duoInner = CGSize(width: 951, height: 669)
        let foldCrease = CGRect(x: 471, y: 0, width: 10, height: 669)
        let innerGeo = DuoLayoutGeometry(
            divisionRect: foldCrease,
            occlusionRects: [],
            posture: .partiallyOpen(angleDegrees: 125)
        )
        let onCrease = innerGeo.clampRadialCenter(
            CGPoint(x: 470, y: 340),
            wheelRadius: wheelRadius,
            in: duoInner,
            safeArea: EdgeInsets()
        )
        #expect(onCrease.x <= foldCrease.minX - wheelRadius * 0.8)
    }

    @MainActor
    @Test("Coordinated duplicate-cluster merge persists across cold GraphStore reload in both directions")
    func coordinatedDuplicateMergePersistsAcrossColdReload() async throws {
        for keepHyphenatedWinner in [true, false] {
            let fm = FileManager.default
            let atlasDir = fm.temporaryDirectory.appendingPathComponent("tc-merge-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: atlasDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: atlasDir) }

            let hyphenURL = atlasDir.appendingPathComponent("usenet-job-posting.md")
            let spacedURL = atlasDir.appendingPathComponent("Usenet job posting.md")
            let referrerURL = atlasDir.appendingPathComponent("origin-story.md")

            try """
            ---
            type: event
            ---
            # Usenet Job Posting

            Canonical entry body.
            """.write(to: hyphenURL, atomically: true, encoding: .utf8)

            try """
            ---
            type: event
            ---
            # Usenet job posting

            Duplicate entry details.
            """.write(to: spacedURL, atomically: true, encoding: .utf8)

            let initialLinkTarget = keepHyphenatedWinner ? "Usenet job posting" : "Usenet Job Posting"
            try """
            ---
            type: concept
            ---
            # Origin Story

            Started from [[\(initialLinkTarget)]].
            """.write(to: referrerURL, atomically: true, encoding: .utf8)

            let store1 = GraphStore()
            store1.load(from: atlasDir, fromBookmark: true)
            for _ in 0..<100 where store1.loadCompletedTick == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store1.graph.nodes.count == 3)
            let clustersBefore = store1.duplicateClusters()
            #expect(clustersBefore.count == 1)

            let cluster = try #require(clustersBefore.first)
            #expect(cluster == ["Usenet job posting", "usenet-job-posting"])

            let winnerID = keepHyphenatedWinner ? "usenet-job-posting" : "Usenet job posting"
            let loserID = keepHyphenatedWinner ? "Usenet job posting" : "usenet-job-posting"

            let mergeError = store1.mergeNode(loserID, into: winnerID)
            #expect(mergeError == nil)
            #expect(store1.duplicateClusters().isEmpty)

            // Cold relaunch into a brand-new GraphStore — verifies coordinatedWrite
            // and coordinatedDelete landed on disk and rewritten wikilinks resolve
            // cleanly without spawning a phantom placeholder duplicate.
            let store2 = GraphStore()
            store2.load(from: atlasDir, fromBookmark: true)
            for _ in 0..<100 where store2.loadCompletedTick == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store2.graph.nodes.count == 2)
            #expect(store2.graph.edges.count == 1)
            #expect(store2.graph.edges.first?.targetID == winnerID)
            #expect(store2.duplicateClusters().isEmpty)
        }
    }

    @MainActor
    @Test("Bundled Miyazaki demo loads and projects cleanly across modern Apple device viewports")
    func bundledDemoLoadsAndProjectsAcrossDeviceMatrix() async throws {
        let store = GraphStore()
        store.resetToDefaultAtlas()
        for _ in 0..<100 where store.graph.nodes.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.graph.nodes.count >= 40)
        #expect(store.graph.edges.count >= 100)

        for spec in store.config.types {
            let (_, _, _, a) = GraphStore.rgba(of: spec.color)
            #expect(a > 0)
        }

        let viewports: [CGSize] = [
            CGSize(width: 402, height: 874),   // iPhone 18 Pro
            CGSize(width: 440, height: 956),   // iPhone 18 Pro Max
            CGSize(width: 466, height: 678),   // iPhone Duo (Closed Outer)
            CGSize(width: 951, height: 669),   // iPhone Duo (Unfolded Inner)
            CGSize(width: 744, height: 1133),  // iPad mini (A20 Pro)
            CGSize(width: 1032, height: 1376), // iPad Pro 13-inch (M5)
            CGSize(width: 1280, height: 820)   // Apple Vision Pro
        ]

        let camera = GraphRenderer.Camera(tx: 15, ty: -25, scale: 1.15)
        for vp in viewports {
            let proj = GraphProjection(camera: camera, viewSize: vp)
            let pWorld = CGPoint(x: 120, y: -80)
            let pScreen = proj.screenPoint(world: pWorld, depth: 1.0)
            let roundTrip = proj.worldPoint(screen: pScreen)
            #expect(abs(roundTrip.x - pWorld.x) < 0.01)
            #expect(abs(roundTrip.y - pWorld.y) < 0.01)
            #expect(proj.screenRadius(worldRadius: 18, depth: 0.5) > 0)
        }
    }
}
