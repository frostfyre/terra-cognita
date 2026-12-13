import Foundation

/// Represents a single node in the heritage graph.
struct Node: Identifiable, Equatable, Hashable {
    /// The unique identifier of the node, typically the name or title.
    let id: String

    /// The human-readable label for the node.
    let label: String

    /// Attributes provide detailed information about the node.
    /// These correspond to columns/fields from imports (e.g., GEXF) or YAML front matter.
    var attributes: [String: String] = [:]

    /// The relative path to the corresponding Markdown file from the atlas, if any.
    var filePath: String?

    /// Cached content of the corresponding Markdown file from the atlas, if loaded.
    /// For very large atlases (`>= AtlasLoader.defaultLazyBodyThreshold` files),
    /// bodies are left `nil` at initial load to keep RAM low on iOS and loaded
    /// lazily via `resolvedMarkdownContent(atlasURL:)` on inspection or AI ops.
    var markdownContent: String?

    /// Returns `markdownContent` if already cached in memory; otherwise reads
    /// and parses the backing `.md` file from `filePath` on demand.
    func resolvedMarkdownContent(atlasURL: URL? = nil) -> String? {
        if let cached = markdownContent { return cached }
        guard let path = filePath, !path.isEmpty else { return nil }
        let didStart = atlasURL?.startAccessingSecurityScopedResource() ?? false
        defer { if didStart { atlasURL?.stopAccessingSecurityScopedResource() } }
        let raw = AtlasLoader.readTextWithFallback(url: URL(fileURLWithPath: path))
        guard !raw.isEmpty else { return nil }
        return MarkdownNoteParser.parse(raw).body
    }

    // MARK: - Common derived attributes for convenience

    var type: String? { attributes["type"] }
    var era: String? { attributes["era"] }
    var folder: String? { attributes["folder"] }

    static func == (lhs: Node, rhs: Node) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
