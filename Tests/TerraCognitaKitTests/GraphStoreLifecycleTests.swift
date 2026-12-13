import Testing
import Foundation
import CoreGraphics
@testable import TerraCognitaKit

@MainActor
@Suite("GraphStore lifecycle, atlas switching, bookmarks & navigation")
struct GraphStoreLifecycleTests {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tc-store-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Switching between equal-sized atlases clears stale positions/camera and bumps ticks")
    func switchingEqualSizeAtlasesResetsSpatialState() async throws {
        let dirA = try makeTempDir("atlasA")
        let dirB = try makeTempDir("atlasB")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        try "# Alpha\n\n[[Beta]]".write(to: dirA.appendingPathComponent("alpha.md"), atomically: true, encoding: .utf8)
        try "# Beta\n\nSecond note.".write(to: dirA.appendingPathComponent("beta.md"), atomically: true, encoding: .utf8)

        try "# Gamma\n\n[[Delta]]".write(to: dirB.appendingPathComponent("gamma.md"), atomically: true, encoding: .utf8)
        try "# Delta\n\nSecond note.".write(to: dirB.appendingPathComponent("delta.md"), atomically: true, encoding: .utf8)

        let store = GraphStore()
        await store.load(from: dirA, persistToUserDefaults: false).value
        #expect(store.graph.nodes.count == 2)
        #expect(store.loadCompletedTick == 1)
        #expect(store.writableAtlasURL == dirA)

        // Simulate a laid-out, panned/zoomed session on Atlas A.
        store.nodePositions = ["alpha": CGPoint(x: 100, y: 200), "beta": CGPoint(x: -50, y: 75)]
        store.lastCamera = GraphRenderer.Camera(tx: 320, ty: -180, scale: 0.25)

        // Switch to Atlas B (same node count = 2!).
        await store.load(from: dirB, persistToUserDefaults: false).value

        #expect(store.graph.nodes.count == 2)
        #expect(store.graph.nodes["gamma"] != nil)
        #expect(store.graph.nodes["alpha"] == nil)
        #expect(store.loadCompletedTick == 2,
                "loadCompletedTick must advance even when switching to an atlas with the same node count")
        #expect(store.nodePositions.isEmpty,
                "stale positions from previous atlas must be cleared on switch")
        #expect(store.lastCamera == nil,
                "stale camera from previous atlas must be cleared on switch")
    }

    @Test("Rapid back-to-back folder loads cancel the older load so the newer folder always wins")
    func rapidBackToBackLoadsCancelPreviousLoad() async throws {
        let dirA = try makeTempDir("rapidA")
        let dirB = try makeTempDir("rapidB")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        // Make Atlas A noticeably larger than Atlas B so A would finish last if not cancelled.
        for i in 0..<150 {
            try "# Old \(i)\n\nBody.".write(
                to: dirA.appendingPathComponent("old-\(i).md"),
                atomically: false, encoding: .utf8)
        }
        try "# Winner\n\nNew atlas.".write(
            to: dirB.appendingPathComponent("winner.md"),
            atomically: true, encoding: .utf8)

        let store = GraphStore()
        let firstTask = store.load(from: dirA, persistToUserDefaults: false)
        let secondTask = store.load(from: dirB, persistToUserDefaults: false)
        await firstTask.value
        await secondTask.value

        #expect(store.writableAtlasURL == dirB)
        #expect(store.graph.nodes.count == 1)
        #expect(store.graph.nodes["winner"] != nil)
    }

    @Test("Loading an empty folder clears graph state and bumps renderRevision")
    func loadingEmptyFolderClearsState() async throws {
        let populated = try makeTempDir("populated")
        let empty = try makeTempDir("empty")
        defer {
            try? FileManager.default.removeItem(at: populated)
            try? FileManager.default.removeItem(at: empty)
        }

        try "# Solo\n\nOnly node.".write(to: populated.appendingPathComponent("solo.md"), atomically: true, encoding: .utf8)

        let store = GraphStore()
        await store.load(from: populated, persistToUserDefaults: false).value
        #expect(store.graph.nodes.count == 1)
        store.nodePositions = ["solo": CGPoint(x: 42, y: 42)]
        store.lastCamera = GraphRenderer.Camera(tx: 10, ty: 20, scale: 1.5)

        let revBefore = store.renderRevision
        await store.load(from: empty, persistToUserDefaults: false).value

        #expect(store.graph.nodes.isEmpty)
        #expect(store.nodePositions.isEmpty)
        #expect(store.lastCamera == nil)
        #expect(store.renderRevision != revBefore)
        #expect(store.loadStatus.lowercased().contains("empty"))
    }

    @Test("createNode, updateNodeBody, duplicate prevention, and deleteNode stay consistent on disk")
    func nodeCrudLifecycleRoundTrip() async throws {
        let dir = try makeTempDir("crud")
        defer { try? FileManager.default.removeItem(at: dir) }

        try AtlasWriter.initializeEmptyAtlas(at: dir)
        let store = GraphStore()
        await store.load(from: dir, persistToUserDefaults: false).value
        #expect(store.writableAtlasURL == dir)

        // 1. Create first node.
        let r1 = store.createNode(label: "Solar Sail", type: "concept", era: "emerging", body: "Propulsion by radiation pressure.")
        let id1: String
        switch r1 {
        case .success(let slug): id1 = slug
        case .failure(let err):
            Issue.record("Expected createNode success, got \(err)")
            return
        }
        #expect(store.graph.nodes[id1]?.label == "Solar Sail")

        // 2. Duplicate label is rejected with .duplicate(existingID:).
        let dup = store.createNode(label: "solar sail", type: "concept", era: nil, body: "Duplicate.")
        if case .failure(.duplicate(let existing)) = dup {
            #expect(existing == id1)
        } else {
            Issue.record("Expected duplicate error, got \(dup)")
        }

        // 3. Create second node linking to the first via Dataview relation.
        let r2 = store.createNode(label: "Lightcraft", type: "work", era: "emerging",
                                  body: "uses:: [[\(id1)]]")
        let id2: String
        switch r2 {
        case .success(let slug): id2 = slug
        case .failure(let err):
            Issue.record("Expected second createNode success, got \(err)")
            return
        }
        #expect(store.graph.edges.contains { $0.sourceID == id2 && $0.targetID == id1 && $0.relationshipType == "uses" })

        // 4. Update node body persists to disk.
        let updateErr = store.updateNodeBody(id1, body: "Updated radiation pressure prose.")
        #expect(updateErr == nil)
        #expect(store.graph.nodes[id1]?.markdownContent?.contains("Updated radiation pressure prose.") == true)

        // 5. Delete removes node and cleans up incident edges.
        let deleteErr = store.deleteNode(id1)
        #expect(deleteErr == nil)
        #expect(store.graph.nodes[id1] == nil)
        #expect(!store.graph.edges.contains { $0.sourceID == id1 || $0.targetID == id1 })
    }

    @Test("AtlasBookmark saves, resolves, and clears without Code=259 errors")
    func bookmarkRoundTrip() throws {
        let bookmarkKey = "TerraCognita.vaultBookmark"
        let priorData = UserDefaults.standard.data(forKey: bookmarkKey)
        let dir = try makeTempDir("bookmark")
        defer {
            if let priorData {
                UserDefaults.standard.set(priorData, forKey: bookmarkKey)
            } else {
                AtlasBookmark.clear()
            }
            try? FileManager.default.removeItem(at: dir)
        }

        let saved = AtlasBookmark.save(dir)
        #expect(saved == true)
        let resolved = AtlasBookmark.load()
        #expect(resolved?.standardizedFileURL == dir.standardizedFileURL)

        AtlasBookmark.clear()
        #expect(AtlasBookmark.load() == nil)
    }

    @Test("NavigationHistory tracks back/forward, deduplicates, clears forward on branch, and caps depth")
    func navigationHistorySemantics() {
        let nav = NavigationHistory()
        let s0 = NavigationHistory.State(selectedNodeID: nil)
        let s1 = NavigationHistory.State(selectedNodeID: "a")
        let s2 = NavigationHistory.State(selectedNodeID: "b")
        let s3 = NavigationHistory.State(selectedNodeID: "c")

        #expect(!nav.canGoBack)
        #expect(!nav.canGoForward)

        // Self-transition is ignored.
        nav.record(s1, previous: s1)
        #expect(!nav.canGoBack)

        nav.record(s1, previous: s0)
        nav.record(s2, previous: s1)
        #expect(nav.canGoBack)
        #expect(nav.back == [s0, s1])

        let back1 = nav.goBack(from: s2)
        #expect(back1 == s1)
        #expect(nav.canGoForward)

        // Navigating to a new node clears forward stack.
        nav.record(s3, previous: s1)
        #expect(!nav.canGoForward)

        // Round-trip back and forward.
        let b = nav.goBack(from: s3)
        #expect(b == s1)
        let f = nav.goForward(from: s1)
        #expect(f == s3)

        // Depth cap at 64 entries.
        nav.clear()
        var prev = s0
        for i in 0..<90 {
            let next = NavigationHistory.State(selectedNodeID: "n\(i)")
            nav.record(next, previous: prev)
            prev = next
        }
        #expect(nav.back.count == 64)
    }
}
