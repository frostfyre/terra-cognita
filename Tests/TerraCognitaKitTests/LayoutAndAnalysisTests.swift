import Testing
import Foundation
import CoreGraphics
@testable import TerraCognitaKit

@Suite("Layout engines & graph topology analysis")
struct LayoutAndAnalysisTests {

    private func assertAllFinite(_ positions: [String: CGPoint], expectedIDs: [String]) {
        #expect(positions.count == expectedIDs.count)
        for id in expectedIDs {
            guard let p = positions[id] else {
                Issue.record("Missing position for node \(id)")
                continue
            }
            #expect(p.x.isFinite && p.y.isFinite, "Position for \(id) must be finite, got \(p)")
        }
    }

    @Test("Deterministic LayoutEngine algorithms position every node with finite coordinates")
    func deterministicLayouts() {
        let ids = (0..<12).map { "n\($0)" }
        var adj: [String: [String]] = [:]
        var edges: [(String, String)] = []
        for i in 1..<12 {
            let parent = "n\((i - 1) / 2)"
            let child = "n\(i)"
            adj[parent, default: []].append(child)
            adj[child, default: []].append(parent)
            edges.append((parent, child))
        }

        // Empty inputs return empty maps.
        #expect(LayoutEngine.grid(nodeIDs: []).isEmpty)
        #expect(LayoutEngine.radial(nodeIDs: [], adjacency: [:], root: nil).isEmpty)
        #expect(LayoutEngine.hierarchical(nodeIDs: [], adjacency: [:], root: nil).isEmpty)

        // Grid is deterministic and exact.
        let g1 = LayoutEngine.grid(nodeIDs: ids)
        let g2 = LayoutEngine.grid(nodeIDs: ids.reversed())
        assertAllFinite(g1, expectedIDs: ids)
        #expect(g1 == g2)

        // Radial places root at origin.
        let rad = LayoutEngine.radial(nodeIDs: ids, adjacency: adj, root: "n0")
        assertAllFinite(rad, expectedIDs: ids)
        #expect(rad["n0"] == .zero)

        // Hierarchical orders BFS levels cleanly.
        let hier = LayoutEngine.hierarchical(nodeIDs: ids, adjacency: adj, root: "n0")
        assertAllFinite(hier, expectedIDs: ids)
        if let rootY = hier["n0"]?.y, let childY = hier["n1"]?.y {
            #expect(childY > rootY, "Children should sit below root in hierarchical layout")
        }

        // Cluster layout with explicit 2-community partition.
        let partition = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset % 2) })
        let clus = LayoutEngine.cluster(nodeIDs: ids, edges: edges, partition: partition)
        assertAllFinite(clus, expectedIDs: ids)

        // Timeline layout spreads nodes across era weights.
        let nodes = ids.enumerated().map { i, id in
            Node(id: id, label: id, attributes: ["era": i < 6 ? "past" : "future"])
        }
        let tl = LayoutEngine.timeline(nodes: nodes, eraWeights: ["past": 0.1, "future": 0.9])
        assertAllFinite(tl, expectedIDs: ids)
    }

    @Test("LayoutEngine.enforceNoOverlap separates coincident nodes")
    func enforceNoOverlapSeparatesPoints() {
        let stacked: [String: CGPoint] = [
            "a": CGPoint(x: 0, y: 0),
            "b": CGPoint(x: 1, y: 0),
            "c": CGPoint(x: 0, y: 1),
            "d": CGPoint(x: 1, y: 1),
        ]
        let separated = LayoutEngine.enforceNoOverlap(stacked, minDistance: 60)
        assertAllFinite(separated, expectedIDs: ["a", "b", "c", "d"])
        let pts = Array(separated.values)
        for i in 0..<pts.count {
            for j in (i + 1)..<pts.count {
                let dist = hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y)
                #expect(dist >= 50, "Nodes should be pushed apart, got \(dist)")
            }
        }
    }

    @Test("ForceDirectedLayout converges cleanly on both O(N^2) and Barnes-Hut (>200) paths")
    func forceDirectedSmallAndBarnesHut() {
        let solver = ForceDirectedLayout(iterations: 40)

        // Empty & singleton edge cases.
        #expect(solver.compute(nodeIDs: [], edges: []).isEmpty)
        #expect(solver.compute(nodeIDs: ["only"], edges: []) == ["only": .zero])

        // Small O(N^2) path (N = 20).
        let smallIDs = (0..<20).map { "s\($0)" }
        let smallEdges = (0..<19).map { ("s\($0)", "s\($0 + 1)") }
        let smallPos = solver.compute(nodeIDs: smallIDs, edges: smallEdges)
        assertAllFinite(smallPos, expectedIDs: smallIDs)

        // Barnes-Hut quadtree path (N = 240 > 200).
        let largeIDs = (0..<240).map { "b\($0)" }
        var largeEdges: [(String, String)] = []
        largeEdges.reserveCapacity(480)
        for i in 0..<240 {
            largeEdges.append(("b\(i)", "b\((i + 1) % 240)"))
            if i % 6 == 0 {
                largeEdges.append(("b\(i)", "b\((i + 17) % 240)"))
            }
        }
        let fastBH = ForceDirectedLayout(iterations: 20)
        let largePos = fastBH.compute(nodeIDs: largeIDs, edges: largeEdges)
        assertAllFinite(largePos, expectedIDs: largeIDs)

        // Positions must actually spread out (not collapse to a single point).
        let xs = largePos.values.map(\.x)
        let ys = largePos.values.map(\.y)
        let spanX = (xs.max() ?? 0) - (xs.min() ?? 0)
        let spanY = (ys.max() ?? 0) - (ys.min() ?? 0)
        #expect(spanX > 50 && spanY > 50)
    }

    @Test("ForceDirectedLayout keeps peripheral and disconnected outer nodes snugly near the core")
    func outerAndDisconnectedNodesStayCloseToCore() {
        // 30-node connected core + 10 single-edge leaves + 10 completely disconnected orphans.
        var ids: [String] = []
        var edges: [(String, String)] = []
        for i in 0..<30 {
            ids.append("core-\(i)")
            if i > 0 {
                edges.append(("core-\(i)", "core-\(i - 1)"))
                edges.append(("core-\(i)", "core-\(i / 2)"))
            }
        }
        for i in 0..<10 {
            let leaf = "leaf-\(i)"
            ids.append(leaf)
            edges.append((leaf, "core-\(i * 3)"))
        }
        for i in 0..<10 {
            ids.append("orphan-\(i)")
        }

        let positions = ForceDirectedLayout().compute(nodeIDs: ids, edges: edges)
        assertAllFinite(positions, expectedIDs: ids)

        let pts = Array(positions.values)
        let cx = pts.map(\.x).reduce(0, +) / CGFloat(pts.count)
        let cy = pts.map(\.y).reduce(0, +) / CGFloat(pts.count)
        let radii = pts.map { hypot($0.x - cx, $0.y - cy) }.sorted()
        let p75 = radii[(radii.count * 3) / 4]
        let maxR = radii.last ?? 0

        #expect(p75 > 50, "Core should remain nicely spread out")
        #expect(maxR <= p75 * 2.2,
                "Outer & disconnected nodes should stay within 2.2× of core radius (got max=\(maxR), p75=\(p75))")
    }

    @Test("GraphAnalysis detects connected components, communities, and bridge nodes")
    func graphAnalysisTopology() {
        var g = Graph(nodes: [:], edges: [])
        // Two tight 4-cliques joined by a single bridge edge (a3 <-> b0), plus an isolated island c0.
        for id in ["a0", "a1", "a2", "a3", "b0", "b1", "b2", "b3", "c0"] {
            g.nodes[id] = Node(id: id, label: id)
        }
        var eid = 0
        func link(_ u: String, _ v: String) {
            eid += 1
            g.edges.append(Edge(id: "e\(eid)", sourceID: u, targetID: v))
        }
        for group in [["a0", "a1", "a2", "a3"], ["b0", "b1", "b2", "b3"]] {
            for i in 0..<group.count {
                for j in (i + 1)..<group.count {
                    link(group[i], group[j])
                }
            }
        }
        link("a3", "b0")

        // Connected components: {a*, b*} and {c0}.
        let comps = GraphAnalysis.connectedComponents(of: g)
        #expect(comps.count == 2)
        let sizes = comps.map(\.count).sorted()
        #expect(sizes == [1, 8])

        // Community partition maps every node to a compact 0..<k index.
        let partition = GraphAnalysis.communityPartition(of: g)
        #expect(partition.count == g.nodes.count)
        let uniqueCommunities = Set(partition.values)
        #expect(uniqueCommunities.min() == 0)
        #expect(uniqueCommunities.max() == uniqueCommunities.count - 1)

        // Bridge nodes with explicit 2-community partition must be exactly a3 and b0.
        let explicitPartition: [String: Int] = [
            "a0": 0, "a1": 0, "a2": 0, "a3": 0,
            "b0": 1, "b1": 1, "b2": 1, "b3": 1,
            "c0": 2,
        ]
        let bridges = GraphAnalysis.bridgeNodes(of: g, partition: explicitPartition)
        #expect(bridges == ["a3", "b0"])
    }

    @Test("Spatial-hash enforceNoOverlap respects pinned nodes and scales cleanly to 1,500 nodes")
    func enforceNoOverlapPinnedAndScale() {
        let pinnedInput: [String: CGPoint] = [
            "anchor": CGPoint(x: 100, y: 100),
            "free": CGPoint(x: 105, y: 100),
        ]
        let out = LayoutEngine.enforceNoOverlap(pinnedInput, pinned: ["anchor"], minDistance: 80)
        #expect(out["anchor"] == CGPoint(x: 100, y: 100), "Pinned node must never move")
        let dist = hypot((out["free"]?.x ?? 0) - 100, (out["free"]?.y ?? 0) - 100)
        #expect(dist >= 79.5, "Free node should absorb full push away from pinned anchor")

        // 1,500 tightly clustered nodes (including exact co-located duplicates) must finish fast with finite coords.
        var big: [String: CGPoint] = [:]
        big.reserveCapacity(1500)
        for i in 0..<1500 {
            let x = CGFloat((i % 40) * 10)
            let y = CGFloat((i / 40) * 10)
            big["n\(i)"] = CGPoint(x: x, y: y)
        }
        let separated = LayoutEngine.enforceNoOverlap(big, minDistance: 40, iterations: 6)
        assertAllFinite(separated, expectedIDs: Array(big.keys))
    }

    @Test("ForceDirectedLayout parallel Barnes-Hut handles large graphs without crashing or producing NaN")
    func forceDirectedParallelBarnesHutStress() {
        let ids = (0..<520).map { "p\($0)" }
        var edges: [(String, String)] = []
        edges.reserveCapacity(1040)
        for i in 0..<520 {
            edges.append(("p\(i)", "p\((i + 1) % 520)"))
            if i % 5 == 0 {
                edges.append(("p\(i)", "p\((i + 37) % 520)"))
            }
        }
        let solver = ForceDirectedLayout(iterations: 15)
        let positions = solver.compute(nodeIDs: ids, edges: edges)
        assertAllFinite(positions, expectedIDs: ids)
    }

    @Test("LayoutPersistence isolates saved layouts per atlas URL")
    func layoutPersistencePerAtlasIsolation() throws {
        let fm = FileManager.default
        let storeDir = fm.temporaryDirectory.appendingPathComponent("tc-layout-store-\(UUID().uuidString)")
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: storeDir) }

        let urlA = URL(fileURLWithPath: "/tmp/tc-test-atlas-A-\(UUID().uuidString)")
        let urlB = URL(fileURLWithPath: "/tmp/tc-test-atlas-B-\(UUID().uuidString)")

        #expect(LayoutPersistence.key(for: urlA) != LayoutPersistence.key(for: urlB))

        var snapA = PersistedLayout()
        snapA.scale = 1.75
        snapA.highlightDepth = 3
        snapA.positions = ["a": .init(CGPoint(x: 12, y: 34))]

        var snapB = PersistedLayout()
        snapB.scale = 0.5
        snapB.highlightDepth = 1
        snapB.positions = ["b": .init(CGPoint(x: -50, y: 80))]

        LayoutPersistence.save(snapA, for: urlA, in: storeDir)
        LayoutPersistence.save(snapB, for: urlB, in: storeDir)

        let loadedA = LayoutPersistence.load(for: urlA, in: storeDir)
        let loadedB = LayoutPersistence.load(for: urlB, in: storeDir)
        #expect(loadedA?.scale == 1.75)
        #expect(loadedA?.highlightDepth == 3)
        #expect(loadedA?.positions["a"]?.cg == CGPoint(x: 12, y: 34))
        #expect(loadedB?.scale == 0.5)
        #expect(loadedB?.highlightDepth == 1)
        #expect(loadedB?.positions["b"]?.cg == CGPoint(x: -50, y: 80))
    }

    @Test("AtlasLoader parallel path (>= 64 files) loads deterministically with exact counts")
    func atlasLoaderParallelLoadDeterminism() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tc-parallel-atlas-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let count = 80
        for i in 0..<count {
            let next = (i + 1) % count
            let md = """
            ---
            type: concept
            ---
            # Concept \(i)

            relates:: [[concept-\(next)]]
            """
            let fileURL = dir.appendingPathComponent("concept-\(i).md")
            try md.write(to: fileURL, atomically: true, encoding: .utf8)
        }

        let (g1, d1) = try AtlasLoader(atlasURL: dir).load()
        let (g2, _) = try AtlasLoader(atlasURL: dir).load()
        #expect(d1.mdFilesFound == count)
        #expect(g1.nodes.count == count)
        #expect(g1.edges.count == count)
        #expect(Set(g1.nodes.keys) == Set(g2.nodes.keys))
    }

    @Test("AtlasLoader defers markdownContent above lazyBodyThreshold and hydrates lazily on demand")
    @MainActor
    func lazyMarkdownContentHydration() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tc-lazy-body-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        for i in 0..<12 {
            let next = (i + 1) % 12
            let md = """
            ---
            type: concept
            era: present
            ---
            # Node \(i)

            Secret prose body for item \(i).

            links:: [[node-\(next)]]
            """
            try md.write(to: dir.appendingPathComponent("node-\(i).md"),
                         atomically: true,
                         encoding: .utf8)
        }

        // Load with a low threshold so lazy body deferral activates.
        let loader = AtlasLoader(atlasURL: dir, lazyBodyThreshold: 10)
        let (graph, _) = try loader.load()

        #expect(graph.nodes.count == 12)
        #expect(graph.edges.count == 12)
        guard let node0 = graph.nodes["node-0"] else {
            Issue.record("Expected node-0 to exist")
            return
        }
        #expect(node0.label == "Node 0")
        #expect(node0.type == "concept")
        #expect(node0.markdownContent == nil, "Body should be deferred above lazyBodyThreshold")

        // On-demand read returns the full body from disk.
        let resolved = node0.resolvedMarkdownContent()
        #expect(resolved?.contains("Secret prose body for item 0.") == true)

        // GraphStore hydration caches the loaded body in place.
        let store = GraphStore(graph: graph)
        let hydrated = store.loadMarkdownContentIfNeeded(for: "node-0")
        #expect(hydrated?.contains("Secret prose body for item 0.") == true)
        #expect(store.graph.nodes["node-0"]?.markdownContent?.contains("Secret prose body for item 0.") == true)
        // Other untouched nodes remain lazy to keep memory low.
        #expect(store.graph.nodes["node-1"]?.markdownContent == nil)
    }
}
