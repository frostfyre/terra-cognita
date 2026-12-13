#!/usr/bin/env swift

// Stress-test Terra Cognita's three heaviest non-UI stages as a function of
// graph size:
//   1. Parallel Barnes-Hut ForceDirectedLayout (O(N log N) multi-core)
//   2. Spatial-hash enforceNoOverlap (O(N) grid)
//   3. Label Propagation community detection + bridge detection (O(E))
//
// Usage:
//   swift -O scripts/stress_test.swift              # default up to 10,000 nodes
//   swift -O scripts/stress_test.swift --max 25000  # include 25,000-node Mac target
//
// Mirrors the current TerraCognitaKit implementations inline so it can run
// standalone with zero SwiftPM build step.

import Foundation
import CoreGraphics

// ----- Parallel Barnes-Hut ForceDirectedLayout -----------------------

private struct SendableMutablePtr<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>
}

struct BarnesHutTree: Sendable {
    private static let maxDepth = 24
    private var nodes: [Node] = []

    struct Node: Sendable {
        var xMin: Double = 0, yMin: Double = 0, xMax: Double = 0, yMax: Double = 0
        var sumX: Double = 0, sumY: Double = 0
        var count: Int = 0
        var firstChild: Int = -1
        var particle: Int = -1
        var size: Double { max(xMax - xMin, yMax - yMin) }
        var cx: Double { (xMin + xMax) * 0.5 }
        var cy: Double { (yMin + yMax) * 0.5 }
    }

    init(particleCount: Int) { nodes.reserveCapacity(particleCount * 4) }

    mutating func build(px: [Double], py: [Double]) {
        nodes.removeAll(keepingCapacity: true)
        let n = px.count
        guard n > 0 else { return }
        var xMin = px[0], xMax = px[0], yMin = py[0], yMax = py[0]
        for i in 1..<n {
            if px[i] < xMin { xMin = px[i] }
            if px[i] > xMax { xMax = px[i] }
            if py[i] < yMin { yMin = py[i] }
            if py[i] > yMax { yMax = py[i] }
        }
        let pad = max(xMax - xMin, yMax - yMin) * 0.05 + 1.0
        var root = Node()
        root.xMin = xMin - pad; root.yMin = yMin - pad
        root.xMax = xMax + pad; root.yMax = yMax + pad
        nodes.append(root)
        for i in 0..<n { insert(particle: i, px: px, py: py, into: 0, depth: 0) }
    }

    private mutating func insert(particle p: Int, px: [Double], py: [Double], into idx: Int, depth: Int) {
        nodes[idx].sumX += px[p]
        nodes[idx].sumY += py[p]
        nodes[idx].count += 1
        if nodes[idx].firstChild == -1 {
            if nodes[idx].particle == -1 { nodes[idx].particle = p; return }
            if depth >= Self.maxDepth || nodes[idx].size < 1e-6 { nodes[idx].particle = -2; return }
            let resident = nodes[idx].particle
            nodes[idx].particle = -1
            subdivide(idx)
            if resident >= 0 { placeIntoChild(particle: resident, px: px, py: py, of: idx, depth: depth + 1) }
        }
        placeIntoChild(particle: p, px: px, py: py, of: idx, depth: depth + 1)
    }

    private mutating func subdivide(_ idx: Int) {
        let b = nodes[idx]
        let mx = b.cx, my = b.cy
        let fc = nodes.count
        var nw = Node(); nw.xMin = b.xMin; nw.yMin = b.yMin; nw.xMax = mx;     nw.yMax = my
        var ne = Node(); ne.xMin = mx;     ne.yMin = b.yMin; ne.xMax = b.xMax; ne.yMax = my
        var sw = Node(); sw.xMin = b.xMin; sw.yMin = my;     sw.xMax = mx;     sw.yMax = b.yMax
        var se = Node(); se.xMin = mx;     se.yMin = my;     se.xMax = b.xMax; se.yMax = b.yMax
        nodes.append(nw); nodes.append(ne); nodes.append(sw); nodes.append(se)
        nodes[idx].firstChild = fc
    }

    private mutating func placeIntoChild(particle p: Int, px: [Double], py: [Double], of idx: Int, depth: Int) {
        let east = px[p] >= nodes[idx].cx ? 1 : 0
        let south = py[p] >= nodes[idx].cy ? 2 : 0
        insert(particle: p, px: px, py: py, into: nodes[idx].firstChild + east + south, depth: depth)
    }

    func repulsion(x: Double, y: Double, kSq: Double, thetaSq: Double, stack: inout [Int]) -> (Double, Double) {
        var fx = 0.0, fy = 0.0
        stack.removeAll(keepingCapacity: true)
        stack.append(0)
        while let idx = stack.popLast() {
            let node = nodes[idx]
            if node.count == 0 { continue }
            let mass = Double(node.count)
            var ddx = x - (node.sumX / mass)
            var ddy = y - (node.sumY / mass)
            let rawDistSq = ddx * ddx + ddy * ddy
            let distSq = max(rawDistSq, 0.0001)
            let s = node.size
            let isLeaf = node.firstChild == -1
            if isLeaf || (s * s) < thetaSq * distSq {
                if isLeaf && node.particle >= 0 && rawDistSq < 0.0001 { continue }
                let dist = sqrt(distSq)
                let f = kSq * mass / dist
                ddx /= dist; ddy /= dist
                fx += ddx * f; fy += ddy * f
            } else {
                let c = node.firstChild
                stack.append(c); stack.append(c + 1); stack.append(c + 2); stack.append(c + 3)
            }
        }
        return (fx, fy)
    }
}

func runForceLayout(n: Int, edges: [(Int, Int)], iterations: Int = 160) -> ContiguousArray<CGPoint> {
    let k = 140.0
    let kSq = k * k
    let thetaSq = 0.64
    let gravity = 0.24
    let coreRadius = max(k * 1.5, k * sqrt(Double(n)) * 0.65)

    var px = [Double](repeating: 0, count: n)
    var py = [Double](repeating: 0, count: n)
    for i in 0..<n {
        let angle = 2 * .pi * Double(i) / Double(n)
        let r = k * 4
        px[i] = cos(angle) * r
        py[i] = sin(angle) * r
    }

    var dx = [Double](repeating: 0, count: n)
    var dy = [Double](repeating: 0, count: n)
    let workers = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), max(1, n / 128))
    let chunkSize = (n + workers - 1) / workers

    for iter in 0..<iterations {
        for i in 0..<n { dx[i] = 0; dy[i] = 0 }
        if n > 200 {
            var tree = BarnesHutTree(particleCount: n)
            tree.build(px: px, py: py)
            let readTree = tree, readPx = px, readPy = py
            dx.withUnsafeMutableBufferPointer { dxBuf in
                dy.withUnsafeMutableBufferPointer { dyBuf in
                    let dxBox = SendableMutablePtr(base: dxBuf.baseAddress!)
                    let dyBox = SendableMutablePtr(base: dyBuf.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: workers) { w in
                        let start = w * chunkSize
                        let end = min(start + chunkSize, n)
                        guard start < end else { return }
                        var stack: [Int] = []; stack.reserveCapacity(64)
                        for i in start..<end {
                            let (fx, fy) = readTree.repulsion(x: readPx[i], y: readPy[i], kSq: kSq, thetaSq: thetaSq, stack: &stack)
                            dxBox.base[i] += fx; dyBox.base[i] += fy
                        }
                    }
                }
            }
        } else {
            for i in 0..<n {
                for j in (i + 1)..<n {
                    var ddx = px[i] - px[j], ddy = py[i] - py[j]
                    let dist = max(sqrt(ddx * ddx + ddy * ddy), 0.01)
                    let f = kSq / dist
                    ddx /= dist; ddy /= dist
                    dx[i] += ddx * f; dy[i] += ddy * f
                    dx[j] -= ddx * f; dy[j] -= ddy * f
                }
            }
        }
        for (i, j) in edges {
            var ddx = px[i] - px[j], ddy = py[i] - py[j]
            let dist = max(sqrt(ddx * ddx + ddy * ddy), 0.01)
            let f = (dist * dist) / k
            ddx /= dist; ddy /= dist
            dx[i] -= ddx * f; dy[i] -= ddy * f
            dx[j] += ddx * f; dy[j] += ddy * f
        }
        for i in 0..<n {
            let r = sqrt(px[i] * px[i] + py[i] * py[i])
            let pull = r > coreRadius ? gravity * (1.0 + 3.0 * min(3.0, (r - coreRadius) / coreRadius)) : gravity
            dx[i] -= px[i] * pull; dy[i] -= py[i] * pull
        }
        let t = max(k * 1.6 * (1.0 - Double(iter) / Double(iterations)), 1.0)
        for i in 0..<n {
            let mag = max(sqrt(dx[i] * dx[i] + dy[i] * dy[i]), 0.01)
            px[i] += (dx[i] / mag) * min(mag, t)
            py[i] += (dy[i] / mag) * min(mag, t)
        }
    }
    var out = ContiguousArray<CGPoint>()
    out.reserveCapacity(n)
    for i in 0..<n { out.append(CGPoint(x: px[i], y: py[i])) }
    return out
}

// ----- Spatial-hash enforceNoOverlap ---------------------------------

struct GridCell: Hashable { let gx: Int; let gy: Int }

func runNoOverlap(_ input: ContiguousArray<CGPoint>, minDistance: CGFloat = 130, iterations: Int = 14) -> ContiguousArray<CGPoint> {
    var pts = input
    let n = pts.count
    let minDistSq = minDistance * minDistance
    let invCell = 1.0 / minDistance
    var buckets: [GridCell: [Int]] = [:]
    buckets.reserveCapacity(n)

    func resolve(_ i: Int, _ j: Int) -> Bool {
        let dx = pts[j].x - pts[i].x, dy = pts[j].y - pts[i].y
        let dSq = dx * dx + dy * dy
        if dSq >= minDistSq || dSq < 1e-9 { return false }
        let dist = sqrt(dSq)
        let push = (minDistance - dist) * 0.5 / dist
        pts[i].x -= dx * push; pts[i].y -= dy * push
        pts[j].x += dx * push; pts[j].y += dy * push
        return true
    }

    for _ in 0..<iterations {
        buckets.removeAll(keepingCapacity: true)
        for i in 0..<n {
            buckets[GridCell(gx: Int(floor(pts[i].x * invCell)), gy: Int(floor(pts[i].y * invCell))), default: []].append(i)
        }
        var moved = false
        for (cell, ids) in buckets {
            for a in 0..<ids.count {
                for b in (a + 1)..<ids.count where resolve(ids[a], ids[b]) { moved = true }
            }
            for nb in [GridCell(gx: cell.gx + 1, gy: cell.gy),
                       GridCell(gx: cell.gx - 1, gy: cell.gy + 1),
                       GridCell(gx: cell.gx,     gy: cell.gy + 1),
                       GridCell(gx: cell.gx + 1, gy: cell.gy + 1)] {
                guard let nbIDs = buckets[nb] else { continue }
                for i in ids { for j in nbIDs where resolve(i, j) { moved = true } }
            }
        }
        if !moved { break }
    }
    return pts
}

// ----- Community & bridge detection (GraphAnalysis) ------------------

func runCommunityAndBridges(n: Int, edges: [(Int, Int)]) -> Int {
    var adj = [[Int]](repeating: [], count: n)
    for (u, v) in edges { adj[u].append(v); adj[v].append(u) }
    var labels = Array(0..<n)
    var order = Array(0..<n)
    for _ in 0..<20 {
        var changed = false
        order.shuffle()
        for id in order where !adj[id].isEmpty {
            var counts: [Int: Int] = [:]
            for nb in adj[id] { counts[labels[nb], default: 0] += 1 }
            if let winner = counts.max(by: { $0.value < $1.value })?.key, labels[id] != winner {
                labels[id] = winner; changed = true
            }
        }
        if !changed { break }
    }
    var bridges = 0
    for i in 0..<n {
        let mine = labels[i]
        if adj[i].contains(where: { labels[$0] != mine }) { bridges += 1 }
    }
    return bridges
}

// ----- Synthetic hub-and-leaf graph ----------------------------------

func syntheticGraph(nodeCount: Int) -> [(Int, Int)] {
    var rng = SystemRandomNumberGenerator()
    let hubCount = max(1, nodeCount / 20)
    var edges: [(Int, Int)] = []
    edges.reserveCapacity(nodeCount * 3)
    for i in 0..<hubCount {
        for j in (i + 1)..<min(hubCount, i + 12) {
            if Double.random(in: 0..<1, using: &rng) < 0.35 { edges.append((i, j)) }
        }
    }
    for leaf in hubCount..<nodeCount {
        let attachments = Int.random(in: 1...3, using: &rng)
        var seen: Set<Int> = []
        for _ in 0..<attachments {
            let h = Int.random(in: 0..<hubCount, using: &rng)
            if seen.insert(h).inserted { edges.append((leaf, h)) }
        }
    }
    return edges
}

// ----- Runner --------------------------------------------------------

func bench(_ block: () -> Void) -> Double {
    let start = CFAbsoluteTimeGetCurrent()
    block()
    return CFAbsoluteTimeGetCurrent() - start
}

func pad(_ s: String, _ w: Int) -> String {
    s.count >= w ? s : s + String(repeating: " ", count: w - s.count)
}

var maxN = 10_000
if let idx = CommandLine.arguments.firstIndex(of: "--max"),
   idx + 1 < CommandLine.arguments.count,
   let parsed = Int(CommandLine.arguments[idx + 1]) {
    maxN = parsed
}

let allSizes = [250, 1_000, 2_500, 5_000, 10_000, 25_000].filter { $0 <= maxN }
let cores = ProcessInfo.processInfo.activeProcessorCount
print("Terra Cognita stress benchmark (\(cores) CPU cores)")
print(pad("nodes", 8) + pad("edges", 10) + pad("BH-layout", 12) + pad("no-overlap", 12) + pad("analysis", 10))
print(String(repeating: "-", count: 52))

for n in allSizes {
    let edges = syntheticGraph(nodeCount: n)
    var pts = ContiguousArray<CGPoint>()
    let layoutT = bench { pts = runForceLayout(n: n, edges: edges) }
    let overlapT = bench { _ = runNoOverlap(pts) }
    let analysisT = bench { _ = runCommunityAndBridges(n: n, edges: edges) }
    print(pad("\(n)", 8)
          + pad("\(edges.count)", 10)
          + pad(String(format: "%.3fs", layoutT), 12)
          + pad(String(format: "%.3fs", overlapT), 12)
          + String(format: "%.3fs", analysisT))
}
