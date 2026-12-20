import Testing
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import TerraCognitaKit

@Suite("On-device Apple Intelligence & semantic retrieval")
struct AppleIntelligenceTests {

    private func sampleGraph() -> Graph {
        var g = Graph(nodes: [:], edges: [])
        g.nodes["miyazaki"] = Node(
            id: "miyazaki",
            label: "Hayao Miyazaki",
            attributes: ["type": "person", "era": "current"],
            markdownContent: "---\ntype: person\n---\nJapanese animator, director, and co-founder of Studio Ghibli known for aviation themes and environmental pacifism."
        )
        g.nodes["ghibli"] = Node(
            id: "ghibli",
            label: "Studio Ghibli",
            attributes: ["type": "institution", "era": "current"],
            markdownContent: "---\ntype: institution\n---\nAnimation studio in Tokyo founded in 1985."
        )
        g.nodes["porco"] = Node(
            id: "porco",
            label: "Porco Rosso",
            attributes: ["type": "work", "era": "blizzard-era"],
            markdownContent: "---\ntype: work\n---\n1992 animated film about an Italian World War I fighter ace flying seaplanes over the Adriatic."
        )
        g.nodes["cooking"] = Node(
            id: "cooking",
            label: "Sourdough Bread",
            attributes: ["type": "concept"],
            markdownContent: "Wild yeast fermentation and artisan baking."
        )
        g.edges = [
            Edge(id: "e1", sourceID: "miyazaki", targetID: "ghibli", relationshipType: "co-founded"),
            Edge(id: "e2", sourceID: "miyazaki", targetID: "porco", relationshipType: "directed"),
        ]
        return g
    }

    @Test("AtlasSemanticIndex ranks relevant nodes ahead of unrelated ones")
    func semanticIndexRanksRelevantNodes() {
        let graph = sampleGraph()
        let hits = AtlasSemanticIndex.search(query: "Italian seaplane aviation pilot",
                                             in: graph,
                                             limit: 4)
        #expect(!hits.isEmpty)
        #expect(hits.first?.node.id == "porco")
        #expect(hits.last?.node.id != "porco")
    }

    @Test("AtlasSemanticIndex excludes specified IDs and honors limit")
    func semanticIndexExcludesAndCaps() {
        let graph = sampleGraph()
        let ranked = AtlasSemanticIndex.rankCandidates(
            for: "animation studio Tokyo",
            in: graph,
            excluding: ["ghibli"],
            limit: 2
        )
        #expect(ranked.count == 2)
        #expect(!ranked.contains { $0.id == "ghibli" })
    }

    @Test("On-device FoundationModels tools search, read, and inspect connections")
    func foundationModelsToolsExecute() async throws {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            let graph = sampleGraph()

            let searchTool = AtlasIntelligenceTools.SearchAtlasTool(graph: graph)
            let searchOut = try await searchTool.call(
                arguments: .init(query: "Studio Ghibli", limit: 3)
            )
            #expect(searchOut.contains("Studio Ghibli"))

            let readTool = AtlasIntelligenceTools.ReadNodeNoteTool(graph: graph)
            let readOut = try await readTool.call(
                arguments: .init(label: "Porco Rosso")
            )
            #expect(readOut.contains("Adriatic"))

            let connTool = AtlasIntelligenceTools.GetNodeConnectionsTool(graph: graph)
            let connOut = try await connTool.call(
                arguments: .init(label: "Hayao Miyazaki")
            )
            #expect(connOut.contains("co-founded"))
            #expect(connOut.contains("Porco Rosso"))
        }
        #endif
    }

    @Test("ContextOptions omits reasoningLevel when on-device model lacks .reasoning capability")
    @MainActor
    func contextOptionsRespectsModelCapabilities() {
        #if canImport(FoundationModels)
        if #available(macOS 27, iOS 27, visionOS 27, *) {
            let model = SystemLanguageModel(useCase: .general,
                                            guardrails: .permissiveContentTransformations)
            let opts = NodeIntelligence.makeContextOptions(for: model,
                                                           includeSchema: true,
                                                           reasoning: .moderate)
            if !model.capabilities.contains(.reasoning) {
                #expect(opts.reasoningLevel == nil,
                        "Must not pass reasoningLevel to models without .reasoning capability")
            } else {
                #expect(opts.reasoningLevel == .moderate)
            }
        }
        #endif
    }

    @Test("Rewrite instructions strictly forbid fabricated conclusions and preserve wikilinks")
    @MainActor
    func rewriteInstructionsPreventFabricatedConclusions() {
        let rules = NodeIntelligence.rewriteInstructions.lowercased()
        #expect(rules.contains("[[wikilink]]"))
        #expect(rules.contains("never invent"))
        #expect(rules.contains("concluding sentence") || rules.contains("summary takeaway"))
    }

    @Test("trimmedBody strips YAML front-matter and caps huge notes inside context budget")
    @MainActor
    func trimmedBodyStripsFrontMatterAndRespectsBudget() {
        let huge = "---\ntype: concept\nera: modern\n---\n" + String(repeating: "Alpha beta gamma. ", count: 2000)
        let trimmed = NodeIntelligence.trimmedBody(huge, budgetChars: 500)
        #expect(!trimmed.contains("type: concept"))
        #expect(trimmed.count <= 505)
        #expect(trimmed.hasSuffix("…"))
    }

    @Test("contextPrompt stays bounded even on huge hub nodes")
    @MainActor
    func contextPromptBoundsHubNeighborsAndBody() {
        var g = Graph(nodes: [:], edges: [])
        let hub = Node(
            id: "hub",
            label: "Central Hub",
            attributes: ["type": "concept"],
            markdownContent: String(repeating: "Long note prose. ", count: 1500)
        )
        g.nodes["hub"] = hub
        for i in 0..<80 {
            let nid = "n\(i)"
            g.nodes[nid] = Node(id: nid, label: "Neighbor \(i)")
            g.edges.append(Edge(id: "e\(i)", sourceID: "hub", targetID: nid))
        }
        let prompt = NodeIntelligence.contextPrompt(for: hub, graph: g)
        #expect(prompt.contains("Central Hub"))
        // Prompt must cap body & neighbor listing so we don't blow on-device contextSize.
        #expect(prompt.count < 7_000)
    }

    @Test("AtlasSemanticIndex handles empty queries and empty graphs safely")
    func semanticIndexEdgeCases() {
        let empty = Graph(nodes: [:], edges: [])
        #expect(AtlasSemanticIndex.search(query: "anything", in: empty, limit: 5).isEmpty)
        #expect(AtlasSemanticIndex.search(query: "   ", in: sampleGraph(), limit: 5).isEmpty)
        #expect(AtlasSemanticIndex.rankCandidates(for: "", in: empty, limit: 5).isEmpty)
    }

    @Test("AtlasSemanticIndex SIMD dotProduct and vector cache work accurately")
    func semanticIndexSIMDAndCaching() {
        let dot = AtlasSemanticIndex.dotProduct([1, 0, 2, -1], [3, 5, 0.5, 2])
        #expect(abs(dot - 2.0) < 0.0001)

        AtlasSemanticIndex.clearCache()
        let g = sampleGraph()
        let first = AtlasSemanticIndex.search(query: "flying aircraft studio", in: g, limit: 5)
        let second = AtlasSemanticIndex.search(query: "flying aircraft studio", in: g, limit: 5)
        #expect(first.map(\.node.id) == second.map(\.node.id))
    }
}
