import Foundation
#if canImport(FoundationModels)
import FoundationModels

/// On-device Apple Intelligence tool suite (`FoundationModels.Tool`)
/// backed directly by an immutable `Graph` snapshot.
///
/// Giving the on-device `LanguageModelSession` live tools lets it search
/// even a 15,000-node atlas, inspect neighbor links, and read related
/// note bodies on demand — without stuffing the entire graph into the
/// context window and without ever leaving the device.
@available(macOS 26, iOS 26, visionOS 26, *)
enum AtlasIntelligenceTools {

    /// Build the default read-only tool set for an atlas snapshot.
    static func makeTools(for graph: Graph) -> [any Tool] {
        guard !graph.nodes.isEmpty else { return [] }
        return [
            SearchAtlasTool(graph: graph),
            ReadNodeNoteTool(graph: graph),
            GetNodeConnectionsTool(graph: graph),
        ]
    }

    // MARK: - 1. Semantic + lexical atlas search

    struct SearchAtlasTool: Tool {
        let name = "searchAtlas"
        let description = "Search the user's atlas for nodes matching a keyword, name, theme, or concept. Returns matching node labels, types, eras, and brief excerpts."

        let graph: Graph

        @Generable
        struct Arguments {
            @Guide(description: "Keyword, person, work, or concept to search for in the atlas")
            let query: String
            @Guide(description: "Maximum number of results to return (1 to 10)", .range(1...10))
            let limit: Int
        }

        func call(arguments: Arguments) async throws -> String {
            let cap = max(1, min(arguments.limit, 10))
            let hits = AtlasSemanticIndex.search(query: arguments.query,
                                                 in: graph,
                                                 limit: cap)
            if hits.isEmpty {
                return "No matching nodes found for \"\(arguments.query)\"."
            }
            return hits.map { hit in
                let n = hit.node
                let typeTag = n.type.map { " [\($0)]" } ?? ""
                let eraTag = n.era.map { " (era: \($0))" } ?? ""
                let snippet = AtlasSemanticIndex.excerpt(from: n.markdownContent ?? "", maxLength: 120)
                if snippet.isEmpty {
                    return "- \(n.label)\(typeTag)\(eraTag)"
                }
                return "- \(n.label)\(typeTag)\(eraTag): \(snippet)"
            }.joined(separator: "\n")
        }
    }

    // MARK: - 2. Read a specific node's note

    struct ReadNodeNoteTool: Tool {
        let name = "readNodeNote"
        let description = "Read the markdown note body and metadata of a specific node in the atlas by its label."

        let graph: Graph

        @Generable
        struct Arguments {
            @Guide(description: "Exact or near-exact label of the node to read")
            let label: String
        }

        func call(arguments: Arguments) async throws -> String {
            let needle = arguments.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return "Please provide a node label." }

            let found = graph.nodes[arguments.label]
                ?? graph.nodes.values.first { $0.label.lowercased() == needle }
                ?? graph.nodes.values.first { $0.id.lowercased() == needle }
                ?? graph.nodes.values.first { $0.label.lowercased().contains(needle) }

            guard let node = found else {
                return "No node named \"\(arguments.label)\" exists in this atlas."
            }

            let kind = node.type ?? "entry"
            let era = node.era.map { ", era: \($0)" } ?? ""
            let body = AtlasSemanticIndex.excerpt(from: node.resolvedMarkdownContent() ?? "", maxLength: 1400)
            return """
            Node: \(node.label) (\(kind)\(era))
            \(body.isEmpty ? "(No body text yet.)" : body)
            """
        }
    }

    // MARK: - 3. Inspect a node's direct graph connections

    struct GetNodeConnectionsTool: Tool {
        let name = "getNodeConnections"
        let description = "List the outbound and inbound graph connections (with relationship types) for a specific node."

        let graph: Graph

        @Generable
        struct Arguments {
            @Guide(description: "Label of the node whose connections to inspect")
            let label: String
        }

        func call(arguments: Arguments) async throws -> String {
            let needle = arguments.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let node = graph.nodes[arguments.label]
                ?? graph.nodes.values.first(where: { $0.label.lowercased() == needle || $0.id.lowercased() == needle }) else {
                return "No node named \"\(arguments.label)\" exists in this atlas."
            }

            let outbound = graph.edges
                .filter { $0.sourceID == node.id }
                .prefix(20)
                .compactMap { edge -> String? in
                    guard let target = graph.nodes[edge.targetID] else { return nil }
                    if let rel = edge.relationshipType, !rel.isEmpty {
                        return "→ [\(rel)] \(target.label)"
                    }
                    return "→ \(target.label)"
                }

            let inbound = graph.edges
                .filter { $0.targetID == node.id }
                .prefix(20)
                .compactMap { edge -> String? in
                    guard let source = graph.nodes[edge.sourceID] else { return nil }
                    if let rel = edge.relationshipType, !rel.isEmpty {
                        return "← [\(rel)] \(source.label)"
                    }
                    return "← \(source.label)"
                }

            if outbound.isEmpty && inbound.isEmpty {
                return "\"\(node.label)\" currently has no connections in the atlas."
            }

            var lines: [String] = ["Connections for \"\(node.label)\":"]
            if !outbound.isEmpty {
                lines.append("Outbound:")
                lines.append(contentsOf: outbound.map { "  \($0)" })
            }
            if !inbound.isEmpty {
                lines.append("Inbound:")
                lines.append(contentsOf: inbound.map { "  \($0)" })
            }
            return lines.joined(separator: "\n")
        }
    }
}
#endif
