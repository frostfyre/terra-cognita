import Foundation

/// Builds a `Graph` (nodes + edges) from an Obsidian-style markdown atlas.
///
/// Per DESIGN.md: "Markdown files remain the canonical backing store, while
/// the graph becomes the primary interaction model." Each `.md` file becomes
/// a node; YAML front-matter becomes node attributes; `[[wikilinks]]` in the
/// body become edges. Inline Dataview-style `key:: [[target]]` lines become
/// typed edges (the `key` is stored as `relationshipType`).
struct AtlasLoader {
    /// Above this `.md` file count, `load()` drops full note prose after
    /// extracting front-matter, titles, links, tags, and embeds so large
    /// 5K–50K-node atlases don't exhaust iPhone RAM. Bodies load on demand
    /// via `Node.resolvedMarkdownContent(atlasURL:)` when inspected or
    /// queried by AI.
    static let defaultLazyBodyThreshold: Int = 1_500

    let atlasURL: URL
    /// Per-atlas ontology + extractor toggles. Defaults preserve the
    /// original behavior; the JackalopeJunction-style case (tag- /
    /// embed-heavy atlases with few wikilinks) wants the extractors on.
    var config: AtlasConfig = .default
    /// File-count threshold above which `node.markdownContent` is omitted
    /// during bulk load and hydrated lazily on demand.
    var lazyBodyThreshold: Int = AtlasLoader.defaultLazyBodyThreshold

    /// Resolves an atlas directory by trying, in order:
    ///   1. The Miyazaki demo atlas bundled with TerraCognitaKit (`Bundle.module`)
    ///   2. The current working directory + `Data/heritage-atlas/heritage-atlas`
    ///      (where the development heritage atlas lives on macOS via swift run)
    ///   3. The executable's parent chain (walks up 8 levels)
    static func defaultAtlas() -> URL? {
        let fm = FileManager.default

        // 1. Library-bundled Miyazaki demo atlas. Always present on iOS
        //    and any Xcode app target; first preference everywhere.
        if let bundled = Bundle.module.url(forResource: "miyazaki-vault",
                                           withExtension: nil) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: bundled.path, isDirectory: &isDir),
               isDir.boolValue {
                return bundled
            }
        }

        // 2. Filesystem fallback for development (swift run, working dir at repo root).
        let needle = "Data/heritage-vault/heritage-vault"
        var candidates: [URL] = []
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        var dir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
        for _ in 0..<8 {
            candidates.append(dir)
            dir = dir.deletingLastPathComponent()
        }
        for base in candidates {
            let url = base.appendingPathComponent(needle)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
        }
        return nil
    }

    /// Per-load counts useful when the graph comes back empty —
    /// distinguishes "enumerator couldn't open the URL at all" (iOS
    /// sandboxing / wrong-folder) from "walked but found no .md"
    /// (user picked a parent above the actual atlas).
    struct Diagnostics {
        var itemsWalked: Int = 0
        var mdFilesFound: Int = 0
        var enumeratorFailed: Bool = false
    }

    /// Loads the entire atlas into a `Graph`. The four extraction
    /// passes run in order:
    ///   1. Walk `.md` files → first-class nodes
    ///   2. Resolve `[[wikilinks]]` → edges between existing nodes
    ///   3. (extractors.placeholders) Dangling wikilinks → ghost nodes
    ///   4. (extractors.tags) `#tag` references → tag-nodes + edges
    ///   5. (extractors.embeds) `![[file.png]]` references → file-nodes + edges
    func load() throws -> (Graph, Diagnostics) {
        let fm = FileManager.default
        var diag = Diagnostics()
        guard let enumerator = fm.enumerator(
            at: atlasURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            diag.enumeratorFailed = true
            return (Graph(nodes: [:], edges: []), diag)
        }

        // Collect markdown file URLs first so large atlases (1K–50K files)
        // can read and parse in parallel across Apple Silicon CPU cores
        // while keeping node ID disambiguation 100% deterministic.
        var mdURLs: [URL] = []
        mdURLs.reserveCapacity(256)
        for case let url as URL in enumerator {
            diag.itemsWalked += 1
            guard url.pathExtension.lowercased() == "md" else { continue }
            diag.mdFilesFound += 1
            let baseName = url.deletingPathExtension().lastPathComponent
            // Skip README and top-level atlas docs.
            if baseName.uppercased() == "README" { continue }
            mdURLs.append(url)
        }

        struct ParsedFile: Sendable {
            let url: URL
            let baseName: String
            let parentFolder: String
            let parsed: MarkdownNoteParser.Parsed
            let tags: [String]
            let embeds: [String]
        }

        let extractTags = config.extractors.tags
        let extractEmbeds = config.extractors.embeds

        @Sendable
        func readAndParse(_ url: URL) -> ParsedFile {
            let baseName = url.deletingPathExtension().lastPathComponent
            let parentFolder = url.deletingLastPathComponent().lastPathComponent
            let raw = Self.readTextWithFallback(url: url)
            let parsed = MarkdownNoteParser.parse(raw)
            let tags = extractTags ? MarkdownNoteParser.extractTags(parsed.body) : []
            let embeds = extractEmbeds ? MarkdownNoteParser.extractEmbeds(parsed.body) : []
            return ParsedFile(
                url: url,
                baseName: baseName,
                parentFolder: parentFolder,
                parsed: parsed,
                tags: tags,
                embeds: embeds
            )
        }

        let parsedFiles: [ParsedFile]
        let fileCount = mdURLs.count
        if fileCount >= 64 {
            // Sort by path before parallel parse so colliding basenames
            // resolve deterministically across runs and filesystems.
            let sortedURLs = mdURLs.sorted { $0.path < $1.path }
            var slots = [ParsedFile?](repeating: nil, count: fileCount)
            let workerCount = min(max(ProcessInfo.processInfo.activeProcessorCount, 2), 8)
            let chunkSize = (fileCount + workerCount - 1) / workerCount
            slots.withUnsafeMutableBufferPointer { buf in
                let box = AtlasSendableMutablePtr(base: buf.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                    let start = worker * chunkSize
                    let end = min(start + chunkSize, fileCount)
                    guard start < end else { return }
                    for i in start..<end {
                        box.base[i] = readAndParse(sortedURLs[i])
                    }
                }
            }
            parsedFiles = slots.compactMap { $0 }
        } else {
            parsedFiles = mdURLs.map(readAndParse)
        }

        let deferBodies = fileCount >= lazyBodyThreshold
        var nodes: [String: Node] = [:]
        nodes.reserveCapacity(parsedFiles.count)
        // (sourceID, targetSlug, relationshipType?) — resolved in a second pass.
        var pendingEdges: [(String, String, String?)] = []
        pendingEdges.reserveCapacity(parsedFiles.count * 2)
        // (sourceID, tagName) and (sourceID, embedFilename) for the
        // synthetic-node extractors.
        var pendingTagRefs: [(String, String)] = []
        var pendingEmbedRefs: [(String, String)] = []

        for file in parsedFiles {
            let baseName = file.baseName
            let parentFolder = file.parentFolder

            // Disambiguate colliding basenames across subfolders (e.g.
            // `2024/notes.md` and `2025/notes.md`) instead of silently
            // overwriting the first file.
            let id: String = {
                if nodes[baseName] == nil { return baseName }
                let qualified = "\(parentFolder)/\(baseName)"
                if nodes[qualified] == nil { return qualified }
                var suffix = 2
                while nodes["\(qualified)-\(suffix)"] != nil { suffix += 1 }
                return "\(qualified)-\(suffix)"
            }()

            var attributes = file.parsed.frontMatter
            attributes["folder"] = parentFolder
            // Default a "type" if front-matter didn't supply one — derived
            // from the containing folder (concepts → concept, etc.).
            if attributes["type"] == nil {
                let folder = attributes["folder"] ?? ""
                if folder.hasSuffix("s") {
                    attributes["type"] = String(folder.dropLast())
                }
            }

            var node = Node(id: id, label: file.parsed.title ?? baseName)
            node.attributes = attributes
            node.filePath = file.url.path
            node.markdownContent = deferBodies ? nil : file.parsed.body
            nodes[id] = node

            for link in file.parsed.links {
                pendingEdges.append((id, link.target, link.relationshipType))
            }
            for tag in file.tags {
                pendingTagRefs.append((id, tag))
            }
            for embed in file.embeds {
                pendingEmbedRefs.append((id, embed))
            }
        }

        // Resolve wikilinks to known nodes. Index by:
        //   1. Node id / filename slug (highest priority)
        //   2. `# Heading` display label (so `[[Hayao Miyazaki]]` resolves
        //      to `hayao-miyazaki.md` instead of spawning a ghost node)
        //   3. `folder/basename` relative path
        //   4. Front-matter `aliases:` entries
        var slugIndex: [String: String] = [:]
        slugIndex.reserveCapacity(nodes.count * 3)
        for id in nodes.keys {
            slugIndex[id.lowercased()] = id
        }
        for (id, node) in nodes {
            let labelKey = node.label.lowercased()
            if slugIndex[labelKey] == nil {
                slugIndex[labelKey] = id
            }
            if let folder = node.attributes["folder"], !folder.isEmpty {
                let pathKey = "\(folder)/\(id)".lowercased()
                if slugIndex[pathKey] == nil {
                    slugIndex[pathKey] = id
                }
            }
            if let aliases = node.attributes["aliases"] ?? node.attributes["alias"] {
                for alias in aliases.split(separator: ",") {
                    let key = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !key.isEmpty && slugIndex[key] == nil {
                        slugIndex[key] = id
                    }
                }
            }
        }

        var edges: [Edge] = []
        var seenEdges: Set<String> = []
        func addEdge(source: String, target: String, kind: String?) {
            guard source != target else { return }
            let edgeID = "\(source)->\(target)\(kind.map { "::\($0)" } ?? "")"
            if seenEdges.contains(edgeID) { return }
            seenEdges.insert(edgeID)
            var edge = Edge(id: edgeID, sourceID: source, targetID: target)
            edge.relationshipType = kind
            edges.append(edge)
        }

        for (sourceID, targetSlug, kind) in pendingEdges {
            let trimmedTarget = targetSlug.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerTarget = trimmedTarget.lowercased()
            // Also try bare basename if the wikilink carries a folder prefix
            // like `[[people/hayao-miyazaki]]`.
            let bareComponent = lowerTarget.split(separator: "/").last.map(String.init) ?? lowerTarget
            if let targetID = slugIndex[lowerTarget] ?? slugIndex[bareComponent] {
                addEdge(source: sourceID, target: targetID, kind: kind)
            } else if config.extractors.placeholders {
                // Dangling wikilink — surface as a hollow placeholder
                // node (Obsidian convention). The placeholder uses the
                // raw target slug as its id; if the user later adds an
                // `.md` with that basename, a re-load picks up the real
                // node and the placeholder vanishes.
                let placeholderID = targetSlug
                if nodes[placeholderID] == nil {
                    var p = Node(id: placeholderID, label: targetSlug)
                    p.attributes = [
                        "type": "placeholder",
                        "synthetic": "true",
                        "placeholder": "true",
                    ]
                    nodes[placeholderID] = p
                    slugIndex[placeholderID.lowercased()] = placeholderID
                }
                addEdge(source: sourceID, target: placeholderID, kind: kind)
            }
        }

        // Tag extractor — every distinct `#tag` becomes a node, every
        // referencing file gets an edge.
        if config.extractors.tags {
            for (sourceID, tag) in pendingTagRefs {
                let tagID = "tag:\(tag.lowercased())"
                if nodes[tagID] == nil {
                    var t = Node(id: tagID, label: "#\(tag)")
                    t.attributes = [
                        "type": "tag",
                        "synthetic": "true",
                    ]
                    nodes[tagID] = t
                }
                addEdge(source: sourceID, target: tagID, kind: "tagged")
            }
        }

        // Embed extractor — every distinct `![[file]]` becomes a node,
        // every referencing file gets an edge.
        if config.extractors.embeds {
            for (sourceID, embed) in pendingEmbedRefs {
                let embedID = "embed:\(embed.lowercased())"
                if nodes[embedID] == nil {
                    var e = Node(id: embedID, label: embed)
                    e.attributes = [
                        "type": "embed",
                        "synthetic": "true",
                        "file": embed,
                    ]
                    nodes[embedID] = e
                }
                addEdge(source: sourceID, target: embedID, kind: "embeds")
            }
        }

        return (Graph(nodes: nodes, edges: edges), diag)
    }

    /// Reads file bytes once and decodes via UTF-8 fast path, falling back
    /// through UTF-16 / Latin-1 / Windows-1252 without reopening the file.
    static func readTextWithFallback(url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        if let s = String(data: data, encoding: .utf8) { return s }
        for enc in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian,
                    .isoLatin1, .windowsCP1252] {
            if let s = String(data: data, encoding: enc) { return s }
        }
        return ""
    }
}

private struct AtlasSendableMutablePtr<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>
}

// MARK: - Markdown note parsing

/// Lightweight parser for the atlas's note format: YAML front-matter,
/// a `# Heading`, body text, and Obsidian/Dataview wikilinks.
enum MarkdownNoteParser {
    struct Parsed: Sendable {
        var frontMatter: [String: String] = [:]
        var title: String?
        var body: String = ""
        var links: [Link] = []
    }

    struct Link: Sendable {
        let target: String          // The file slug (before `|`, before `#`)
        let relationshipType: String?  // The key of a `key:: [[target]]` line, if any
    }

    /// Normalize input text before parsing:
    ///   - Strip a leading UTF-8 / UTF-16 BOM if present.
    ///   - Collapse `\r\n` and lone `\r` to `\n`.
    ///   - Drop all C0 control characters except `\n` and `\t`.
    /// Defensive against GEXF / Windows / legacy-tool inputs that
    /// otherwise produce empty renders on iOS via SwiftUI's
    /// AttributedString markdown parser.
    static func sanitize(_ raw: String) -> String {
        // Zero-allocation fast path: 99%+ of markdown files are clean LF UTF-8
        // with no BOM, CR, or disallowed control scalars.
        var needsWork = raw.hasPrefix("\u{FEFF}")
        if !needsWork {
            for b in raw.utf8 {
                if (b < 0x20 && b != 0x0A && b != 0x09) || b == 0x7F {
                    needsWork = true
                    break
                }
            }
        }
        if !needsWork { return raw }

        var s = raw
        // Strip UTF-8 BOM (U+FEFF) at the very start, if present.
        if s.hasPrefix("\u{FEFF}") {
            s.removeFirst()
        }
        // Normalize newlines.
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
             .replacingOccurrences(of: "\r", with: "\n")
        // Drop disallowed control characters. C0 range is 0x00..0x1F;
        // we keep `\n` (0x0A) and `\t` (0x09), drop the rest. Also
        // drop the lone DEL (0x7F) which slips in sometimes.
        let out = s.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            let v = scalar.value
            if v == 0x0A || v == 0x09 { return scalar }
            if v < 0x20 || v == 0x7F { return nil }
            return scalar
        }
        return String(String.UnicodeScalarView(out))
    }

    static func parse(_ raw: String) -> Parsed {
        var result = Parsed()
        // Normalize whitespace and strip stray control characters.
        // GEXF imports frequently carry `\r\n` (Windows) or lone `\r`
        // from their source. Even rarer sources (Claude-generated GEXF,
        // legacy tools) sneak in NULLs, vertical tabs, form feeds, or
        // BOMs. macOS's text renderer shrugs these off; iOS's
        // `AttributedString` markdown parser silently produces an
        // empty render when fed text with embedded control chars,
        // which reads externally as "iOS broke the body."
        var body = sanitize(raw)

        // --- Front matter ---
        if body.hasPrefix("---\n") || body.hasPrefix("---\r\n") {
            let afterFirstFence = body.dropFirst(body.hasPrefix("---\r\n") ? 5 : 4)
            if let endRange = afterFirstFence.range(of: "\n---") {
                let frontText = afterFirstFence[..<endRange.lowerBound]
                result.frontMatter = parseFrontMatter(String(frontText))
                let afterFenceIndex = afterFirstFence.index(endRange.upperBound, offsetBy: 0)
                var rest = String(afterFirstFence[afterFenceIndex...])
                if rest.hasPrefix("\n") { rest.removeFirst() }
                if rest.hasPrefix("\r\n") { rest.removeFirst(2) }
                body = rest
            }
        }

        // --- Title from first `# Heading` ---
        for line in body.split(separator: "\n", maxSplits: 8, omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                result.title = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        result.body = body
        result.links = extractLinks(body)
        return result
    }

    // Pre-compiled once for the process lifetime — avoids compiling 3
    // regexes per `.md` file on large folders (30K+ compiles on 10K notes).
    private static let linkRegex = try! NSRegularExpression(
        pattern: #"(?<!!)\[\[([^\]\n|#]+)(?:[#|][^\]\n]*)?\]\]"#
    )
    private static let tagRegex = try! NSRegularExpression(
        pattern: #"(?:^|\s)#([A-Za-z][\w-]*)"#
    )
    private static let embedRegex = try! NSRegularExpression(
        pattern: #"!\[\[([^\]\n|]+)(?:\|[^\]\n]*)?\]\]"#
    )

    /// Extracts every `[[wikilink]]` (excluding `![[embed]]`) from the text.
    /// Lines that look like `key:: [[target]]` produce typed edges.
    static func extractLinks(_ text: String) -> [Link] {
        // Fast skip when the note body contains no wikilinks at all.
        guard text.contains("[[") else { return [] }
        var links: [Link] = []

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            // Avoid NSString bridging & regex dispatch on prose lines without `[[`.
            guard rawLine.contains("[[") else { continue }
            let line = String(rawLine)
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            var relType: String?
            if let dvRange = line.range(of: "::") {
                let prefix = line[..<dvRange.lowerBound]
                    .trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty,
                   prefix.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
                    relType = prefix
                }
            }

            let matches = linkRegex.matches(in: line, range: fullRange)
            for m in matches where m.numberOfRanges >= 2 {
                let target = nsLine.substring(with: m.range(at: 1))
                    .trimmingCharacters(in: .whitespaces)
                if target.isEmpty { continue }
                links.append(Link(target: target, relationshipType: relType))
            }
        }
        return links
    }

    static func extractTags(_ text: String) -> [String] {
        let ns = text as NSString
        let matches = tagRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { m -> String? in
            guard m.numberOfRanges >= 2 else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
    }

    static func extractEmbeds(_ text: String) -> [String] {
        let ns = text as NSString
        let matches = embedRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { m -> String? in
            guard m.numberOfRanges >= 2 else { return nil }
            return ns.substring(with: m.range(at: 1))
                .trimmingCharacters(in: .whitespaces)
        }
    }

    /// Minimal YAML front-matter: `key: value` and `key: [a, b]` styles.
    /// Values are stored as strings; arrays are joined with `, `.
    static func parseFrontMatter(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("[") && value.hasSuffix("]") {
                value = String(value.dropFirst().dropLast())
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: ", ")
            }
            if !key.isEmpty { out[key] = value }
        }
        return out
    }
}
