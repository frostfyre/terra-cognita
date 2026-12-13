#!/usr/bin/env swift
// Generates realistic, scale-free, multi-community GEXF 1.2 benchmark graphs
// for stress-testing Terra Cognita's GEXF importer, layout engine, and Metal renderer.
//
// Usage:
//   swift scripts/generate_benchmark_gexf.swift --nodes 10000 --avg-degree 4.5 --communities 18 --output Data/benchmarks/benchmark-10k.gexf
//   swift scripts/generate_benchmark_gexf.swift --nodes 25000 --avg-degree 4.5 --communities 30 --output Data/benchmarks/benchmark-25k.gexf

import Foundation

struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(upperBound: Int) -> Int {
        guard upperBound > 1 else { return 0 }
        return Int(next() % UInt64(upperBound))
    }
    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

var nodeCount = 10_000
var avgDegree = 4.5
var communityCount = 18
var seed: UInt64 = 0x7E22A_C06417A
var outputPath = "Data/benchmarks/benchmark-10k.gexf"

let args = CommandLine.arguments
var i = 1
while i < args.count {
    switch args[i] {
    case "--nodes", "-n":
        if i + 1 < args.count, let v = Int(args[i + 1]), v >= 10 { nodeCount = v; i += 1 }
    case "--avg-degree", "-d":
        if i + 1 < args.count, let v = Double(args[i + 1]), v >= 1 { avgDegree = v; i += 1 }
    case "--communities", "-c":
        if i + 1 < args.count, let v = Int(args[i + 1]), v >= 1 { communityCount = v; i += 1 }
    case "--seed":
        if i + 1 < args.count, let v = UInt64(args[i + 1]) { seed = v; i += 1 }
    case "--output", "-o":
        if i + 1 < args.count { outputPath = args[i + 1]; i += 1 }
    case "--help", "-h":
        print("""
        Usage: swift scripts/generate_benchmark_gexf.swift [options]
          --nodes, -n        Number of nodes (default: 10000)
          --avg-degree, -d   Approximate average degree (default: 4.5)
          --communities, -c  Number of thematic communities (default: 18)
          --seed             64-bit RNG seed
          --output, -o       Output .gexf file path
        """)
        exit(0)
    default:
        break
    }
    i += 1
}

let types = ["person", "concept", "institution", "event", "work"]
let eras = ["deep-past", "classical", "modern", "contemporary", "emerging"]
let relations = ["influences", "inspired-by", "collaborated-with", "part-of", "founded", "relates-to"]
let domains = [
    "Cartography", "Acoustics", "Optics", "Cybernetics", "Botany", "Typography",
    "Astronomy", "Architecture", "Hydrology", "Linguistics", "Geodesy", "Metallurgy",
    "Ecology", "Cryptography", "Choreography", "Thermodynamics", "Paleontology",
    "Mycology", "Oceanography", "Navigation", "Clockmaking", "Ceramics", "Photonics",
    "Topography", "Glaciology", "Semiotics", "Harmonics", "Meteorology", "Aeronautics", "Kinetics"
]
let prefixes = [
    "Atlas", "Meridian", "Helios", "Cairn", "Aether", "Vesper", "Lumen", "Tidal",
    "Sable", "Ochre", "Cobalt", "Quarry", "Strata", "Vector", "Prism", "Fathom",
    "Delta", "Solstice", "Boreal", "Zephyr", "Bramble", "Vortex", "Kestrel", "Beryl"
]

var rng = SplitMix64(seed: seed)

let outURL = URL(fileURLWithPath: outputPath)
let fm = FileManager.default
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
if fm.fileExists(atPath: outURL.path) {
    try fm.removeItem(at: outURL)
}
fm.createFile(atPath: outURL.path, contents: nil)
let handle = try FileHandle(forWritingTo: outURL)
defer { try? handle.close() }

var buffer = Data()
buffer.reserveCapacity(1 << 20) // 1 MB write buffer
func emit(_ string: String) throws {
    buffer.append(contentsOf: string.utf8)
    if buffer.count >= (1 << 20) {
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }
}
func flush() throws {
    if !buffer.isEmpty {
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }
}

let startTime = Date()

try emit("""
<?xml version="1.0" encoding="UTF-8"?>
<gexf xmlns="http://www.gexf.net/1.2draft" version="1.2">
  <meta lastmodifieddate="2026-12-01">
    <creator>Terra Cognita Benchmark Generator</creator>
    <description>Synthetic scale-free multi-community benchmark (\(nodeCount) nodes)</description>
  </meta>
  <graph mode="static" defaultedgetype="directed">
    <attributes class="node">
      <attribute id="0" title="type" type="string"/>
      <attribute id="1" title="era" type="string"/>
      <attribute id="2" title="community" type="string"/>
      <attribute id="3" title="description" type="string"/>
    </attributes>
    <attributes class="edge">
      <attribute id="0" title="relation" type="string"/>
    </attributes>
    <nodes>

""")

// Assign each node to a community and keep per-community preferential-attachment
// pools so hub nodes emerge naturally inside every cluster.
var communityMembers: [[Int]] = Array(repeating: [], count: communityCount)
var communityHubPool: [[Int]] = Array(repeating: [], count: communityCount)
var nodeCommunity = [Int](repeating: 0, count: nodeCount)

for id in 0..<nodeCount {
    let comm = id % communityCount
    nodeCommunity[id] = comm
    communityMembers[comm].append(id)

    let domain = domains[comm % domains.count]
    let prefix = prefixes[(id / communityCount) % prefixes.count]
    let type = types[rng.nextInt(upperBound: types.count)]
    let era = eras[rng.nextInt(upperBound: eras.count)]
    let label = "\(prefix) \(domain) \(id + 1)"
    let desc = "Benchmark \(type) in the \(domain) cluster (\(era) era), node #\(id + 1)."

    try emit("""
      <node id="n\(id)" label="\(label)">
        <attvalues>
          <attvalue for="0" value="\(type)"/>
          <attvalue for="1" value="\(era)"/>
          <attvalue for="2" value="\(domain)"/>
          <attvalue for="3" value="\(desc)"/>
        </attvalues>
      </node>

""")
}

try emit("    </nodes>\n    <edges>\n")

// Preferential attachment within communities (~88% of edges) + cross-community
// bridge edges (~12%) so ForceDirectedLayout forms distinct constellations with
// meaningful bridge nodes.
let edgesPerNode = max(1, Int((avgDegree / 2.0).rounded()))
var edgeID = 0

for src in 0..<nodeCount {
    let comm = nodeCommunity[src]
    let pool = communityHubPool[comm]
    var targets: [Int] = []
    targets.reserveCapacity(edgesPerNode + 1)

    // Vary local edge count slightly around `edgesPerNode` for natural degree distribution.
    let k = max(1, edgesPerNode + (rng.nextInt(upperBound: 3) - 1))
    for _ in 0..<k {
        let isBridge = rng.nextUnit() < 0.12
        let dst: Int
        if isBridge && src > communityCount {
            let otherComm = (comm + 1 + rng.nextInt(upperBound: max(1, communityCount - 1))) % communityCount
            let otherPool = communityHubPool[otherComm]
            if !otherPool.isEmpty {
                dst = otherPool[rng.nextInt(upperBound: otherPool.count)]
            } else {
                dst = rng.nextInt(upperBound: src)
            }
        } else if !pool.isEmpty {
            dst = pool[rng.nextInt(upperBound: pool.count)]
        } else if src > 0 {
            dst = rng.nextInt(upperBound: src)
        } else {
            continue
        }
        guard dst != src, !targets.contains(dst) else { continue }
        targets.append(dst)

        let rel = isBridge ? "bridges" : relations[rng.nextInt(upperBound: relations.count)]
        try emit("      <edge id=\"e\(edgeID)\" source=\"n\(src)\" target=\"n\(dst)\"><attvalues><attvalue for=\"0\" value=\"\(rel)\"/></attvalues></edge>\n")
        edgeID += 1

        // Preferential attachment: higher-degree hubs appear more often in the pool.
        if communityHubPool[nodeCommunity[dst]].count < 200_000 {
            communityHubPool[nodeCommunity[dst]].append(dst)
        }
    }
    if communityHubPool[comm].count < 200_000 {
        communityHubPool[comm].append(src)
    }
}

try emit("    </edges>\n  </graph>\n</gexf>\n")
try flush()

let elapsed = Date().timeIntervalSince(startTime)
let sizeBytes = (try? fm.attributesOfItem(atPath: outURL.path)[.size] as? Int64) ?? 0
let sizeMB = Double(sizeBytes) / (1024 * 1024)
print(String(format: "Generated %@: %d nodes, %d edges, %d communities (%.2f MB) in %.2fs",
             outputPath, nodeCount, edgeID, communityCount, sizeMB, elapsed))
