import Testing
import Foundation
@testable import TerraCognitaKit

@Suite("GEXF import, large-scale stress & RecipeExecutor")
struct GEXFAndRecipeImportTests {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tc-import-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("GEXFImporter preserves front-matter, prose attributes, typed relations, and additive re-imports")
    func gexfFullRoundTripAndAdditiveReimport() throws {
        let root = try makeTempDir("gexf-rt")
        defer { try? FileManager.default.removeItem(at: root) }

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gexf xmlns="http://www.gexf.net/1.2draft" version="1.2">
          <graph mode="static" defaultedgetype="directed">
            <attributes class="node">
              <attribute id="0" title="type" type="string"/>
              <attribute id="1" title="era" type="string"/>
              <attribute id="2" title="description" type="string"/>
              <attribute id="3" title="notes" type="string"/>
            </attributes>
            <attributes class="edge">
              <attribute id="0" title="relation" type="string"/>
            </attributes>
            <nodes>
              <node id="n1" label="Ada / Lovelace: Notes">
                <attvalues>
                  <attvalue for="0" value="person"/>
                  <attvalue for="1" value="classical"/>
                  <attvalue for="2" value="Pioneering mathematician who authored the first published algorithm."/>
                </attvalues>
              </node>
              <node id="n2" label="Analytical Engine">
                <attvalues>
                  <attvalue for="0" value="work"/>
                  <attvalue for="1" value="classical"/>
                  <attvalue for="2" value="Proposed mechanical general-purpose computer."/>
                </attvalues>
              </node>
            </nodes>
            <edges>
              <edge id="e1" source="n1" target="n2">
                <attvalues><attvalue for="0" value="wrote algorithm for"/></attvalues>
              </edge>
            </edges>
          </graph>
        </gexf>
        """
        let gexfURL = root.appendingPathComponent("ada.gexf")
        try xml.write(to: gexfURL, atomically: true, encoding: .utf8)

        let atlasURL = root.appendingPathComponent("atlas")
        let doc = try GEXFImporter.parse(fileURL: gexfURL)
        #expect(doc.nodes.count == 2)
        #expect(doc.edges.count == 1)

        let firstWrite = try GEXFImporter.writeAtlas(doc, to: atlasURL)
        #expect(firstWrite == 2)

        let (graph, _) = try AtlasLoader(atlasURL: atlasURL).load()
        #expect(graph.nodes.count == 2)
        #expect(graph.edges.count == 1)
        #expect(graph.edges.first?.relationshipType == "wrote-algorithm-for")
        let ada = graph.nodes.values.first { $0.label.contains("Ada") }
        #expect(ada?.attributes["era"] == "classical")
        #expect(ada?.markdownContent?.contains("first published algorithm") == true)

        // Additive re-import into the same folder must NOT overwrite existing notes.
        let secondWrite = try GEXFImporter.writeAtlas(doc, to: atlasURL)
        #expect(secondWrite == 2)
        let (reloaded, _) = try AtlasLoader(atlasURL: atlasURL).load()
        #expect(reloaded.nodes.count == 4)
    }

    @Test("GEXFImporter rejects malformed XML with ImportError.parseFailed")
    func gexfMalformedXMLThrows() throws {
        let root = try makeTempDir("gexf-bad")
        defer { try? FileManager.default.removeItem(at: root) }

        let badURL = root.appendingPathComponent("broken.gexf")
        try "<gexf><graph><nodes><node id=\"1\">".write(to: badURL, atomically: true, encoding: .utf8)

        #expect(throws: GEXFImporter.ImportError.self) {
            _ = try GEXFImporter.parse(fileURL: badURL)
        }
    }

    @Test("Large GEXF stress round-trip (1,000 nodes / 3,000 edges) parses, writes, and reloads intact")
    func gexfLargeScaleStressRoundTrip() throws {
        let root = try makeTempDir("gexf-1k")
        defer { try? FileManager.default.removeItem(at: root) }

        let nodeCount = 1_000
        let edgeCount = 3_000
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gexf xmlns="http://www.gexf.net/1.2draft" version="1.2">
          <graph mode="static" defaultedgetype="directed">
            <attributes class="node">
              <attribute id="0" title="type" type="string"/>
            </attributes>
            <attributes class="edge">
              <attribute id="0" title="relation" type="string"/>
            </attributes>
            <nodes>

        """
        xml.reserveCapacity(400_000)
        let types = ["person", "concept", "institution", "event", "work"]
        for i in 0..<nodeCount {
            xml += "<node id=\"n\(i)\" label=\"Node \(i)\"><attvalues><attvalue for=\"0\" value=\"\(types[i % types.count])\"/></attvalues></node>\n"
        }
        xml += "</nodes><edges>\n"
        for i in 0..<edgeCount {
            let src = i % nodeCount
            let dst = (src + 1 + (i / nodeCount) * 7) % nodeCount
            xml += "<edge id=\"e\(i)\" source=\"n\(src)\" target=\"n\(dst)\"><attvalues><attvalue for=\"0\" value=\"links-to\"/></attvalues></edge>\n"
        }
        xml += "</edges></graph></gexf>\n"

        let gexfURL = root.appendingPathComponent("stress-1k.gexf")
        try xml.write(to: gexfURL, atomically: false, encoding: .utf8)

        let atlasURL = root.appendingPathComponent("atlas-1k")
        let doc = try GEXFImporter.parse(fileURL: gexfURL)
        #expect(doc.nodes.count == nodeCount)
        #expect(doc.edges.count == edgeCount)

        let written = try GEXFImporter.writeAtlas(doc, to: atlasURL)
        #expect(written == nodeCount)

        let (graph, diag) = try AtlasLoader(atlasURL: atlasURL).load()
        #expect(diag.mdFilesFound == nodeCount)
        #expect(graph.nodes.count == nodeCount)
        #expect(graph.edges.count == edgeCount)
    }

    @Test("RecipeExecutor deterministically materializes matched files and config")
    func recipeExecutorMaterializesFilesAndConfig() throws {
        let root = try makeTempDir("recipe")
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("source")
        let dst = root.appendingPathComponent("atlas")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("docs"), withIntermediateDirectories: true)

        try "struct Engine { let r = Renderer() }".write(to: src.appendingPathComponent("src/Engine.swift"), atomically: true, encoding: .utf8)
        try "struct Renderer {}".write(to: src.appendingPathComponent("src/Renderer.swift"), atomically: true, encoding: .utf8)
        try "# Architecture\nUses Engine.".write(to: src.appendingPathComponent("docs/Arch.md"), atomically: true, encoding: .utf8)

        let recipe = ImportRecipe(
            summary: "Map Swift modules and docs",
            nodeRules: [
                .init(typeName: "module", color: "#55AAFF", filePattern: "*.swift", labelStrategy: .basename),
                .init(typeName: "doc", color: "#FFAA44", filePattern: "*.md", labelStrategy: .basename),
            ],
            edgeRules: [
                .init(sourceType: "doc", targetType: "module", strategy: .nameReference),
            ]
        )

        let outcome = try RecipeExecutor.execute(recipe, source: src, destination: dst)
        #expect(outcome.nodesByType["module"] == 2)
        #expect(outcome.nodesByType["doc"] == 1)
        #expect(outcome.totalNodes == 3)
        #expect(outcome.edgesCreated == 1)

        let (graph, _) = try AtlasLoader(atlasURL: dst).load()
        #expect(graph.nodes.count == 3)
        #expect(graph.edges.count == 1)
        let loadedConfig = AtlasConfig.load(from: dst)
        #expect(loadedConfig.types.contains { $0.name == "module" })
        #expect(loadedConfig.types.contains { $0.name == "doc" })
    }
}
