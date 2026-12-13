import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Render-side helpers shared across the Metal and Canvas renderers.
extension GraphStore {

    /// World-space position for a node id, if a layout pass has
    /// committed one. Returns `nil` while the graph is loading or
    /// before the first settle.
    func layoutPosition(for nodeID: String) -> CGPoint? {
        nodePositions[nodeID]
    }

    /// Node radius in world units for a known degree — kept in
    /// lockstep across Metal discs, Canvas discs, and overlays (5–64).
    nonisolated static func nodeRadius(forDegree degree: Int) -> CGFloat {
        let base = renderMinNodeRadius
            + renderDegreeRadiusFactor * CGFloat(sqrt(Double(degree)))
        return min(base, renderMaxNodeRadius)
    }

    /// Node radius in world units. Prefer `Self.nodeRadius(forDegree:)`
    /// with a cached adjacency table inside hot loops.
    func nodeRadius(for nodeID: String) -> CGFloat {
        Self.nodeRadius(forDegree: graph.adjacencyDegree(of: nodeID))
    }

    /// RGBA components (0–1) of a node's display color. Resolves
    /// the `TypeSpec` from `config`, then platform-converts the
    /// SwiftUI Color via UIKit/AppKit. Falls back to a soft warm
    /// white when the type is unrecognized.
    func nodeColorComponents(for node: Node) -> (Float, Float, Float, Float) {
        let color = config.typeSpec(named: node.type)?.color ?? .white
        return Self.rgba(of: color)
    }

    static func rgba(of color: Color) -> (Float, Float, Float, Float) {
        #if canImport(UIKit)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Float(r), Float(g), Float(b), Float(a))
        #elseif canImport(AppKit)
        let ns = NSColor(color).usingColorSpace(.displayP3)
            ?? NSColor(color).usingColorSpace(.sRGB)
            ?? NSColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Float(r), Float(g), Float(b), Float(a))
        #else
        return (0.85, 0.85, 0.85, 1.0)
        #endif
    }
}

// MARK: - Shared node sizing constants (5–64 band)
private let renderMinNodeRadius: CGFloat = 5.0
private let renderDegreeRadiusFactor: CGFloat = 5.0
private let renderMaxNodeRadius: CGFloat = 64.0

// MARK: - Graph adjacency degree

extension Graph {
    /// Undirected degree of a node — count of edges where this id is
    /// either endpoint. O(edges) per call; hot paths should use a
    /// prebuilt adjacency map.
    func adjacencyDegree(of nodeID: String) -> Int {
        var n = 0
        for edge in edges {
            if edge.sourceID == nodeID || edge.targetID == nodeID { n += 1 }
        }
        return n
    }
}
