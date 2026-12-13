import Foundation
import CoreGraphics

/// Force-directed graph layout (Fruchterman–Reingold variant, tuned to feel
/// close to Gephi's Force Atlas 2). Attractive forces along edges, repulsive
/// forces between every pair of nodes, gentle gravity toward the origin, and
/// a cooling schedule that lets the simulation settle.
///
/// Pure value-typed inputs and outputs so it's safe to run on a background
/// `Task` and hand the result back to the main actor.
struct ForceDirectedLayout: Sendable {
    /// Bumped whenever physics tuning changes meaningfully so cached
    /// `layout.json` files recompute once with the improved proportions.
    static let tuningVersion: Int = 2

    /// Iteration count. The simulation converges visibly by ~120 on
    /// the atlas scale we ship at; the rest of the runs just refine
    /// the look. 160 strikes the balance between snappy and pretty.
    var iterations: Int = 160
    /// Ideal edge length. Bigger value = more spread.
    var idealEdgeLength: Double = 140
    /// Multiplier on the cooling temperature curve. Bigger = larger steps.
    var temperatureScale: Double = 1.6
    /// Base gravity pulling nodes gently toward (0, 0) inside the core.
    /// Beyond the core radius, radial gravity ramps up smoothly so
    /// low-degree and disconnected outer nodes form a tight halo
    /// around the constellation rather than flying 10× away.
    var gravity: Double = 0.24

    func compute(nodeIDs: [String], edges: [(String, String)]) -> [String: CGPoint] {
        let n = nodeIDs.count
        guard n > 0 else { return [:] }
        if n == 1 { return [nodeIDs[0]: .zero] }

        var idIndex: [String: Int] = [:]
        idIndex.reserveCapacity(n)
        for (i, id) in nodeIDs.enumerated() { idIndex[id] = i }

        // Seed positions on a noisy ring so the simulation has something to
        // spread out from. Pure random scatter sometimes traps nodes inside
        // dense clusters they should be on the edge of.
        var px = [Double](repeating: 0, count: n)
        var py = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let angle = 2 * .pi * Double(i) / Double(n)
            let r = idealEdgeLength * 4 + Double.random(in: -10...10)
            px[i] = cos(angle) * r
            py[i] = sin(angle) * r
        }

        // Resolve edges into integer index pairs.
        var edgeIdx: [(Int, Int)] = []
        edgeIdx.reserveCapacity(edges.count)
        for (s, t) in edges {
            if let i = idIndex[s], let j = idIndex[t], i != j {
                edgeIdx.append((i, j))
            }
        }

        let k = idealEdgeLength
        let kSquared = k * k

        var dx = [Double](repeating: 0, count: n)
        var dy = [Double](repeating: 0, count: n)

        // Barnes-Hut kicks in above this threshold. Below it, the
        // naive O(n²) pass is faster — the quadtree's per-iteration
        // build cost dominates at small N.
        let useBarnesHut = n > 200
        let theta = 0.8  // higher = more approximation, faster

        for iter in 0..<iterations {
            for i in 0..<n { dx[i] = 0; dy[i] = 0 }

            if useBarnesHut {
                // O(n log n) repulsion via Barnes-Hut quadtree.
                // Build tree per iteration — particles have moved.
                var tree = BarnesHutTree(particleCount: n)
                tree.build(px: px, py: py)

                // Parallelize read-only tree walks across Apple Silicon CPU
                // cores for large graphs. Each worker owns a disjoint slice of
                // `dx`/`dy` and reuses one stack buffer across all its nodes
                // (eliminating millions of per-node heap allocations).
                let workerCount = min(max(ProcessInfo.processInfo.activeProcessorCount, 1),
                                      max(1, n / 128))
                if workerCount > 1 {
                    let readOnlyTree = tree
                    let readPx = px
                    let readPy = py
                    let chunkSize = (n + workerCount - 1) / workerCount
                    dx.withUnsafeMutableBufferPointer { dxBuf in
                        dy.withUnsafeMutableBufferPointer { dyBuf in
                            let dxBox = SendableMutablePtr(base: dxBuf.baseAddress!)
                            let dyBox = SendableMutablePtr(base: dyBuf.baseAddress!)
                            DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                                let start = worker * chunkSize
                                let end = min(start + chunkSize, n)
                                guard start < end else { return }
                                var stack: [Int] = []
                                stack.reserveCapacity(64)
                                for i in start..<end {
                                    let (fx, fy) = readOnlyTree.repulsion(
                                        onParticleAt: readPx[i], py: readPy[i],
                                        kSquared: kSquared, theta: theta,
                                        stack: &stack)
                                    dxBox.base[i] += fx
                                    dyBox.base[i] += fy
                                }
                            }
                        }
                    }
                } else {
                    var stack: [Int] = []
                    stack.reserveCapacity(64)
                    for i in 0..<n {
                        let (fx, fy) = tree.repulsion(
                            onParticleAt: px[i], py: py[i],
                            kSquared: kSquared, theta: theta,
                            stack: &stack)
                        dx[i] += fx
                        dy[i] += fy
                    }
                }
            } else {
                // Repulsive forces — every pair (O(n²)).
                for i in 0..<n {
                    let xi = px[i], yi = py[i]
                    for j in (i + 1)..<n {
                        var ddx = xi - px[j]
                        var ddy = yi - py[j]
                        let distSq = ddx * ddx + ddy * ddy
                        let dist = max(sqrt(distSq), 0.01)
                        let force = kSquared / dist
                        ddx /= dist
                        ddy /= dist
                        dx[i] += ddx * force
                        dy[i] += ddy * force
                        dx[j] -= ddx * force
                        dy[j] -= ddy * force
                    }
                }
            }

            // Attractive forces along edges.
            for (i, j) in edgeIdx {
                var ddx = px[i] - px[j]
                var ddy = py[i] - py[j]
                let dist = max(sqrt(ddx * ddx + ddy * ddy), 0.01)
                let force = (dist * dist) / k
                ddx /= dist
                ddy /= dist
                dx[i] -= ddx * force
                dy[i] -= ddy * force
                dx[j] += ddx * force
                dy[j] += ddy * force
            }

            // Scale-invariant radial gravity: gentle inside the core so
            // clusters breathe and separate organically, ramping smoothly
            // outside the core radius (~0.65 * k * sqrt(n)) so peripheral
            // leaves and disconnected islands orbit snugly near the core.
            let coreRadius = max(k * 1.5, k * sqrt(Double(n)) * 0.65)
            for i in 0..<n {
                let r = sqrt(px[i] * px[i] + py[i] * py[i])
                let pull: Double
                if r > coreRadius {
                    let excessRatio = min(3.0, (r - coreRadius) / coreRadius)
                    pull = gravity * (1.0 + 3.0 * excessRatio)
                } else {
                    pull = gravity
                }
                dx[i] -= px[i] * pull
                dy[i] -= py[i] * pull
            }

            // Cooling schedule: large early steps, shrinking to ~1 by the end.
            let t = max(k * temperatureScale * (1.0 - Double(iter) / Double(iterations)), 1.0)
            for i in 0..<n {
                let mag = max(sqrt(dx[i] * dx[i] + dy[i] * dy[i]), 0.01)
                let stepX = (dx[i] / mag) * min(mag, t)
                let stepY = (dy[i] / mag) * min(mag, t)
                px[i] += stepX
                py[i] += stepY
            }
        }

        Self.compactOutliers(px: &px, py: &py, idealEdgeLength: k)

        var out: [String: CGPoint] = [:]
        out.reserveCapacity(n)
        for i in 0..<n {
            out[nodeIDs[i]] = CGPoint(x: px[i], y: py[i])
        }
        return out
    }

    /// Gently tethers extreme peripheral / disconnected outliers toward
    /// the rim of the main constellation while preserving exact angle,
    /// relative ordering, and zero distortion inside the core (<= 1.35× p75).
    private static func compactOutliers(px: inout [Double],
                                        py: inout [Double],
                                        idealEdgeLength k: Double) {
        let n = px.count
        guard n >= 6 else { return }

        // Compute centroid and radial distances from it.
        var cx = 0.0, cy = 0.0
        for i in 0..<n { cx += px[i]; cy += py[i] }
        cx /= Double(n)
        cy /= Double(n)

        var radii = [Double](repeating: 0, count: n)
        for i in 0..<n {
            radii[i] = hypot(px[i] - cx, py[i] - cy)
        }
        let sorted = radii.sorted()
        let p75 = max(sorted[(n * 3) / 4], k * 1.2)
        let softRim = p75 * 1.35
        let maxAdditionalSpan = p75 * 0.65

        for i in 0..<n {
            let r = radii[i]
            guard r > softRim else { continue }
            let excess = r - softRim
            // Smooth monotonic compression: asymptotically approaches softRim + maxAdditionalSpan (~2.0× p75).
            let compressed = softRim + (excess * maxAdditionalSpan) / (excess + maxAdditionalSpan)
            let ratio = compressed / r
            px[i] = cx + (px[i] - cx) * ratio
            py[i] = cy + (py[i] - cy) * ratio
        }
    }
}

private struct SendableMutablePtr<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>
}

// MARK: - Barnes-Hut quadtree

/// Barnes-Hut quadtree for n-body repulsion. Trades exactness for
/// O(n log n) per iteration by approximating distant clusters of
/// particles as a single point-mass at their center of mass when
/// the cluster's bounding size over the distance is below `theta`.
///
/// Layout is flat — children live in a single growable array so the
/// hot inner loop walks contiguous memory rather than chasing
/// reference-counted node pointers. This is the perf-critical
/// difference between "Barnes-Hut speeds layout up" and "Barnes-Hut
/// is slower than the naive O(n²) at our scale."
private struct BarnesHutTree: Sendable {
    /// Maximum tree depth to guard against infinite subdivision when
    /// two particles land on identical coordinates.
    private static let maxDepth = 24

    /// Flat node storage. Index 0 is always the root.
    private var nodes: [Node] = []
    /// Bounds derived from particle extents at build time.
    private var rootBounds: Bounds = Bounds()

    struct Node: Sendable {
        /// Bounds of this node's region.
        var bounds: Bounds = Bounds()
        /// Sum of x · mass over all contained particles.
        var sumX: Double = 0
        /// Sum of y · mass over all contained particles.
        var sumY: Double = 0
        /// Number of particles in this node — also serves as mass
        /// (every particle weighs 1 in this layout).
        var count: Int = 0
        /// First-child index when this is an internal node.
        /// `-1` means leaf. Children occupy 4 consecutive slots
        /// starting at this index, in NW / NE / SW / SE order.
        var firstChild: Int = -1
        /// Particle index when this is a leaf with a single body.
        /// `-1` means empty leaf; `-2` means co-located multi-body leaf
        /// capped at `maxDepth`.
        var particle: Int = -1
    }

    struct Bounds: Sendable {
        var xMin: Double = 0
        var yMin: Double = 0
        var xMax: Double = 0
        var yMax: Double = 0

        var size: Double { max(xMax - xMin, yMax - yMin) }
        var cx: Double { (xMin + xMax) * 0.5 }
        var cy: Double { (yMin + yMax) * 0.5 }
    }

    init(particleCount: Int) {
        // Rough capacity hint — a sparsely-populated tree has roughly
        // 2-4 nodes per particle. Reserve enough to avoid most realloc.
        nodes.reserveCapacity(particleCount * 4)
    }

    mutating func build(px: [Double], py: [Double]) {
        nodes.removeAll(keepingCapacity: true)
        let n = px.count
        guard n > 0 else { return }

        var xMin = px[0], xMax = px[0]
        var yMin = py[0], yMax = py[0]
        for i in 1..<n {
            if px[i] < xMin { xMin = px[i] }
            if px[i] > xMax { xMax = px[i] }
            if py[i] < yMin { yMin = py[i] }
            if py[i] > yMax { yMax = py[i] }
        }
        // Pad so particles aren't on the boundary.
        let pad = max(xMax - xMin, yMax - yMin) * 0.05 + 1.0
        rootBounds = Bounds(xMin: xMin - pad, yMin: yMin - pad,
                            xMax: xMax + pad, yMax: yMax + pad)

        var root = Node()
        root.bounds = rootBounds
        nodes.append(root)

        for i in 0..<n {
            insert(particle: i, px: px, py: py, into: 0, depth: 0)
        }
    }

    private mutating func insert(particle p: Int,
                                 px: [Double], py: [Double],
                                 into idx: Int,
                                 depth: Int) {
        // Accumulate COM along the way down.
        let x = px[p], y = py[p]
        nodes[idx].sumX += x
        nodes[idx].sumY += y
        nodes[idx].count += 1

        if nodes[idx].firstChild == -1 {
            // Leaf path.
            if nodes[idx].particle == -1 {
                // Empty leaf — just stash the particle here.
                nodes[idx].particle = p
                return
            }
            // Guard against co-located particles causing unbounded subdivision.
            if depth >= Self.maxDepth || nodes[idx].bounds.size < 1e-6 {
                nodes[idx].particle = -2
                return
            }
            // Occupied leaf — subdivide. Move the resident
            // particle into the right child, then recurse for
            // the new one too.
            let resident = nodes[idx].particle
            nodes[idx].particle = -1
            subdivide(idx)
            if resident >= 0 {
                placeIntoChild(particle: resident,
                               px: px, py: py, of: idx, depth: depth + 1)
            }
        }
        placeIntoChild(particle: p, px: px, py: py, of: idx, depth: depth + 1)
    }

    private mutating func subdivide(_ idx: Int) {
        let b = nodes[idx].bounds
        let mx = b.cx
        let my = b.cy
        let firstChild = nodes.count
        // NW, NE, SW, SE — appended directly with zero temporary array allocation.
        var nw = Node(); nw.bounds = Bounds(xMin: b.xMin, yMin: b.yMin, xMax: mx, yMax: my)
        var ne = Node(); ne.bounds = Bounds(xMin: mx, yMin: b.yMin, xMax: b.xMax, yMax: my)
        var sw = Node(); sw.bounds = Bounds(xMin: b.xMin, yMin: my, xMax: mx, yMax: b.yMax)
        var se = Node(); se.bounds = Bounds(xMin: mx, yMin: my, xMax: b.xMax, yMax: b.yMax)
        nodes.append(nw)
        nodes.append(ne)
        nodes.append(sw)
        nodes.append(se)
        nodes[idx].firstChild = firstChild
    }

    private mutating func placeIntoChild(particle p: Int,
                                         px: [Double], py: [Double],
                                         of idx: Int,
                                         depth: Int) {
        let parentBounds = nodes[idx].bounds
        let east = px[p] >= parentBounds.cx ? 1 : 0
        let south = py[p] >= parentBounds.cy ? 2 : 0
        let child = nodes[idx].firstChild + east + south
        insert(particle: p, px: px, py: py, into: child, depth: depth)
    }

    /// Repulsion accumulator for a single source particle, walking
    /// the tree iteratively using a caller-owned reusable stack buffer
    /// (zero heap allocations per particle).
    func repulsion(onParticleAt x: Double, py y: Double,
                   kSquared: Double, theta: Double,
                   stack: inout [Int]) -> (Double, Double) {
        guard !nodes.isEmpty else { return (0, 0) }
        var fx = 0.0
        var fy = 0.0
        stack.removeAll(keepingCapacity: true)
        stack.append(0)
        let thetaSq = theta * theta

        while let idx = stack.popLast() {
            let node = nodes[idx]
            if node.count == 0 { continue }
            let mass = Double(node.count)
            let cx = node.sumX / mass
            let cy = node.sumY / mass
            var ddx = x - cx
            var ddy = y - cy
            let rawDistSq = ddx * ddx + ddy * ddy
            let distSq = max(rawDistSq, 0.0001)
            let s = node.bounds.size

            // Use this cell as a point-mass if it's a leaf or the
            // size/distance criterion is satisfied (s/d < theta).
            let isLeaf = node.firstChild == -1
            if isLeaf || (s * s) < thetaSq * distSq {
                // Skip self-interaction — single-particle leaf containing
                // the query particle itself.
                if isLeaf && node.particle >= 0 && rawDistSq < 0.0001 {
                    continue
                }
                let dist = sqrt(distSq)
                let force = kSquared * mass / dist
                ddx /= dist
                ddy /= dist
                fx += ddx * force
                fy += ddy * force
            } else {
                // Recurse into the four children.
                let c = node.firstChild
                stack.append(c)
                stack.append(c + 1)
                stack.append(c + 2)
                stack.append(c + 3)
            }
        }
        return (fx, fy)
    }
}
