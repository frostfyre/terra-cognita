import Foundation
import os
#if canImport(Accelerate)
import Accelerate
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// 100% on-device semantic + lexical retrieval over an atlas `Graph`.
///
/// Combines fast token/substring matching (for proper nouns and exact
/// references) with Apple's on-device `NLEmbedding` sentence vectors
/// accelerated via `Accelerate` (`vDSP_dotpr`) and an in-memory vector
/// cache so repeated queries & AI tool calls don't re-encode note text.
/// Used both by:
///   • `NodeIntelligence` / `SearchAtlasTool` to feed the on-device
///     Apple Intelligence model the *most relevant* nodes from even a
///     15K-node atlas (instead of an arbitrary `prefix(120)` slice), and
///   • `NodeSearchView` (⌘F) to surface conceptual matches alongside
///     direct label hits.
enum AtlasSemanticIndex {

    struct RankedNode: Sendable {
        let node: Node
        let score: Double
        let isSemanticMatch: Bool
    }

    // MARK: - Normalized vector cache (thread-safe, bounded)

    private struct VectorCacheKey: Hashable, Sendable {
        let lang: String
        let nodeID: String
        let summaryHash: Int
    }

    private struct VectorCacheState: Sendable {
        var vectors: [VectorCacheKey: [Float]] = [:]
    }

    private static let vectorCache = OSAllocatedUnfairLock(initialState: VectorCacheState())
    private static let maxCachedVectors = 20_000

    /// Clear cached node embeddings (useful in tests or low-memory pressure).
    static func clearCache() {
        vectorCache.withLock { $0.vectors.removeAll() }
    }

    /// Number of currently cached normalized node vectors (primarily for tests).
    static var cachedVectorCount: Int {
        vectorCache.withLock { $0.vectors.count }
    }

    /// Return up to `limit` nodes from `graph` ranked by combined
    /// lexical + on-device semantic relevance to `queryText`.
    static func rankCandidates(
        for queryText: String,
        in graph: Graph,
        excluding excludedIDs: Set<String> = [],
        limit: Int = 80
    ) -> [Node] {
        let pool = graph.nodes.values.filter { !excludedIDs.contains($0.id) }
        guard pool.count > limit else {
            return pool.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        }
        let ranked = search(query: queryText, in: graph, excluding: excludedIDs, limit: limit)
        if ranked.count >= limit {
            return ranked.map(\.node)
        }
        // Pad remaining slots with highest-degree hubs so the LLM still
        // has anchor landmarks for the atlas.
        let picked = Set(ranked.map(\.node.id))
        var degrees: [String: Int] = [:]
        degrees.reserveCapacity(graph.nodes.count)
        for edge in graph.edges {
            degrees[edge.sourceID, default: 0] += 1
            degrees[edge.targetID, default: 0] += 1
        }
        let remainder = pool
            .filter { !picked.contains($0.id) }
            .sorted { (degrees[$0.id] ?? 0) > (degrees[$1.id] ?? 0) }
            .prefix(limit - ranked.count)
        return ranked.map(\.node) + remainder
    }

    /// Ranked lexical + on-device embedding search over `graph`.
    /// Safe to call from background tasks or tool invocations.
    static func search(
        query: String,
        in graph: Graph,
        excluding excludedIDs: Set<String> = [],
        limit: Int = 20
    ) -> [RankedNode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let queryLower = trimmed.lowercased()
        let queryTokens = extractKeywords(from: trimmed)

        // Stage 1: Fast lexical pass across every node.
        var lexicalScored: [(node: Node, lex: Double)] = []
        lexicalScored.reserveCapacity(min(graph.nodes.count, 512))

        for node in graph.nodes.values where !excludedIDs.contains(node.id) {
            let lex = lexicalScore(queryLower: queryLower,
                                   queryTokens: queryTokens,
                                   node: node)
            if lex > 0 {
                lexicalScored.append((node, lex))
            }
        }

        // Stage 2: On-device NLEmbedding semantic similarity using cached
        // unit vectors + Accelerate `vDSP_dotpr`. Cached vectors score in
        // ~100 ns/node; cold misses are capped per query so first-search
        // latency stays snappy even on 25K-node graphs.
        var combined: [RankedNode] = []
        #if canImport(NaturalLanguage)
        if let (langCode, emb) = sentenceEmbedding(for: trimmed) {
            let clippedQuery = String(trimmed.prefix(320))
            if let qVec = normalizedVector(for: clippedQuery, using: emb) {
                let lexMap = Dictionary(
                    lexicalScored.map { ($0.node.id, $0.lex) },
                    uniquingKeysWith: { max($0, $1) }
                )

                // Prioritize lexical hits first, then score remaining nodes
                // (all cached nodes + up to 450 cold embeds per query).
                let topLex = lexicalScored
                    .sorted { $0.lex > $1.lex }
                    .prefix(250)
                    .map(\.node)
                var seen = Set(topLex.map(\.id))
                var candidates: [Node] = Array(topLex)
                candidates.reserveCapacity(min(graph.nodes.count, 2000))
                for node in graph.nodes.values where !excludedIDs.contains(node.id) && !seen.contains(node.id) {
                    candidates.append(node)
                    seen.insert(node.id)
                }

                let coldBudget = graph.nodes.count <= 800 ? graph.nodes.count : 450
                var coldEmbedsUsed = 0
                var newEntries: [(VectorCacheKey, [Float])] = []
                newEntries.reserveCapacity(min(coldBudget, 128))
                combined.reserveCapacity(min(candidates.count, 256))

                let dim = qVec.count
                for node in candidates {
                    let lex = lexMap[node.id] ?? 0
                    let doc = embeddingSummary(for: node)
                    let cacheKey = VectorCacheKey(
                        lang: langCode,
                        nodeID: node.id,
                        summaryHash: stableHash(doc)
                    )
                    let cached: [Float]? = vectorCache.withLock { $0.vectors[cacheKey] }
                    let dVec: [Float]?
                    if let cached {
                        dVec = cached
                    } else if coldEmbedsUsed < coldBudget {
                        coldEmbedsUsed += 1
                        if let computed = normalizedVector(for: doc, using: emb) {
                            newEntries.append((cacheKey, computed))
                            dVec = computed
                        } else {
                            dVec = nil
                        }
                    } else {
                        dVec = nil
                    }

                    let sim: Double
                    if let dVec, dVec.count == dim {
                        // Unit vectors: cosine distance = 1 - dot(q, d), in [0, 2].
                        let cosSim = dotProduct(qVec, dVec)
                        let dist = Double(1.0 - cosSim)
                        sim = dist.isFinite ? max(0.0, 1.0 - (dist / 1.35)) : 0.0
                    } else {
                        sim = 0.0
                    }

                    let total = lex + sim * 2.2
                    if total > 0.32 {
                        combined.append(RankedNode(
                            node: node,
                            score: total,
                            isSemanticMatch: lex == 0 && sim > 0.28
                        ))
                    }
                }

                if !newEntries.isEmpty {
                    let batch = newEntries
                    vectorCache.withLock { state in
                        if state.vectors.count + batch.count > maxCachedVectors {
                            state.vectors.removeAll(keepingCapacity: true)
                        }
                        for (k, v) in batch {
                            state.vectors[k] = v
                        }
                    }
                }
            }
        }
        #endif

        if combined.isEmpty {
            combined = lexicalScored.map {
                RankedNode(node: $0.node, score: $0.lex, isSemanticMatch: false)
            }
        }

        combined.sort {
            if abs($0.score - $1.score) > 0.001 { return $0.score > $1.score }
            return $0.node.label.localizedCaseInsensitiveCompare($1.node.label) == .orderedAscending
        }
        return Array(combined.prefix(limit))
    }

    // MARK: - Helpers

    #if canImport(NaturalLanguage)
    private static func sentenceEmbedding(for text: String) -> (String, NLEmbedding)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let lang = recognizer.dominantLanguage ?? .english
        if let emb = NLEmbedding.sentenceEmbedding(for: lang) {
            return (lang.rawValue, emb)
        }
        if let en = NLEmbedding.sentenceEmbedding(for: .english) {
            return (NLLanguage.english.rawValue, en)
        }
        return nil
    }

    /// Encode `text` into an L2-normalized `Float` vector so cosine
    /// similarity reduces to a single SIMD `vDSP_dotpr` call.
    private static func normalizedVector(for text: String,
                                         using embedding: NLEmbedding) -> [Float]? {
        guard let raw = embedding.vector(for: text), !raw.isEmpty else { return nil }
        var vec = [Float](repeating: 0, count: raw.count)
        var normSq: Float = 0
        for i in 0..<raw.count {
            let f = Float(raw[i])
            vec[i] = f
            normSq += f * f
        }
        guard normSq > 1e-12 else { return nil }
        let invNorm = 1.0 / sqrt(normSq)
        #if canImport(Accelerate)
        var scale = invNorm
        vDSP_vsmul(vec, 1, &scale, &vec, 1, vDSP_Length(vec.count))
        #else
        for i in 0..<vec.count { vec[i] *= invNorm }
        #endif
        return vec
    }
    #endif

    @inline(__always)
    static func dotProduct(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        #if canImport(Accelerate)
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(n))
        return result
        #else
        var sum: Float = 0
        for i in 0..<n { sum += a[i] * b[i] }
        return sum
        #endif
    }

    private static func stableHash(_ s: String) -> Int {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return Int(truncatingIfNeeded: h)
    }

    private static func embeddingSummary(for node: Node) -> String {
        let typePart = node.type.map { " (\($0))" } ?? ""
        let snippet = excerpt(from: node.markdownContent ?? "", maxLength: 160)
        if snippet.isEmpty {
            return node.label + typePart
        }
        return "\(node.label)\(typePart): \(snippet)"
    }

    static func excerpt(from rawMarkdown: String, maxLength: Int) -> String {
        var body = rawMarkdown
        if body.hasPrefix("---"),
           body.count > 3,
           let end = body.range(of: "\n---",
                                range: body.index(body.startIndex, offsetBy: 3)..<body.endIndex) {
            body = String(body[end.upperBound...])
        }
        let cleaned = body
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxLength { return cleaned }
        return String(cleaned.prefix(maxLength)) + "…"
    }

    private static func extractKeywords(from text: String) -> Set<String> {
        var out: Set<String> = []
        #if canImport(NaturalLanguage)
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = text
        tagger.enumerateTags(in: text.startIndex..<text.endIndex,
                             unit: .word,
                             scheme: .lemma,
                             options: [.omitWhitespace, .omitPunctuation, .omitOther]) { tag, range in
            let token = (tag?.rawValue ?? String(text[range])).lowercased()
            if token.count >= 3 && !stopWords.contains(token) {
                out.insert(token)
            }
            return true
        }
        #endif
        if out.isEmpty {
            let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
            for w in words where w.count >= 3 {
                let s = String(w)
                if !stopWords.contains(s) { out.insert(s) }
            }
        }
        return out
    }

    private static func lexicalScore(queryLower: String,
                                     queryTokens: Set<String>,
                                     node: Node) -> Double {
        let labelLower = node.label.lowercased()
        var score: Double = 0
        if labelLower == queryLower {
            score += 10.0
        } else if labelLower.hasPrefix(queryLower) {
            score += 6.0
        } else if labelLower.contains(queryLower) {
            score += 4.0
        }

        if !queryTokens.isEmpty {
            let bodyLower = (node.markdownContent ?? "").prefix(800).lowercased()
            var labelHits = 0
            var bodyHits = 0
            for token in queryTokens {
                if labelLower.contains(token) {
                    labelHits += 1
                } else if bodyLower.contains(token) {
                    bodyHits += 1
                }
            }
            let norm = Double(max(queryTokens.count, 1))
            score += (Double(labelHits) / norm) * 3.5
            score += (Double(bodyHits) / norm) * 1.5
        }
        return score
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "have", "were",
        "was", "are", "been", "being", "into", "about", "what", "when", "where",
        "which", "their", "there", "these", "those", "they", "them", "then",
        "than", "also", "just", "more", "most", "some", "such", "only", "very",
        "your", "note", "notes", "node", "nodes", "graph", "atlas", "link"
    ]
}
