import XCTest
@testable import TerraCognitaKit

final class FolderImportTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tc-folder-import-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testWikilinkResolvesByTitleRelativePathAndAliasesWithoutPlaceholders() throws {
        let root = try makeTempDir("resolve")
        defer { try? FileManager.default.removeItem(at: root) }

        let peopleDir = root.appendingPathComponent("people")
        let worksDir = root.appendingPathComponent("works")
        try FileManager.default.createDirectory(at: peopleDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worksDir, withIntermediateDirectories: true)

        try """
        ---
        type: person
        aliases: Miya-san, The Director
        ---
        # Hayao Miyazaki

        Co-founder of Studio Ghibli.
        """.write(to: peopleDir.appendingPathComponent("hayao-miyazaki.md"),
                  atomically: true, encoding: .utf8)

        try """
        ---
        type: work
        ---
        # Spirited Away

        directed-by:: [[Hayao Miyazaki]]
        also-known:: [[people/hayao-miyazaki]]
        mentored-by:: [[Miya-san]]
        """.write(to: worksDir.appendingPathComponent("spirited-away.md"),
                  atomically: true, encoding: .utf8)

        var cfg = AtlasConfig.default
        cfg.extractors.placeholders = true
        let (graph, diag) = try AtlasLoader(atlasURL: root, config: cfg).load()

        XCTAssertEqual(diag.mdFilesFound, 2)
        // Must have ONLY the 2 real nodes — zero phantom placeholder nodes.
        XCTAssertEqual(graph.nodes.count, 2)
        XCTAssertNotNil(graph.nodes["hayao-miyazaki"])
        XCTAssertNotNil(graph.nodes["spirited-away"])

        // All 3 typed edges must resolve to `hayao-miyazaki`.
        let outEdges = graph.edges.filter { $0.sourceID == "spirited-away" }
        XCTAssertEqual(outEdges.count, 3)
        XCTAssertTrue(outEdges.allSatisfy { $0.targetID == "hayao-miyazaki" })
    }

    func testEmbedsDoNotSpawnDuplicatePlaceholderNodes() throws {
        let root = try makeTempDir("embeds")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        # Field Notes

        See diagram ![[sketch.png]] and reference [[Other Concept]].
        """.write(to: root.appendingPathComponent("field-notes.md"),
                  atomically: true, encoding: .utf8)

        var cfg = AtlasConfig.default
        cfg.extractors.placeholders = true
        cfg.extractors.embeds = true
        let (graph, _) = try AtlasLoader(atlasURL: root, config: cfg).load()

        // `sketch.png` should exist ONLY as `embed:sketch.png`, never as a placeholder.
        XCTAssertNotNil(graph.nodes["embed:sketch.png"])
        XCTAssertNil(graph.nodes["sketch.png"])
        // Regular dangling wikilink `[[Other Concept]]` still creates a placeholder.
        XCTAssertNotNil(graph.nodes["Other Concept"])
        XCTAssertEqual(graph.nodes["Other Concept"]?.attributes["placeholder"], "true")
    }

    func testCollidingBasenamesAcrossSubfoldersBothLoad() throws {
        let root = try makeTempDir("collide")
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("2024")
        let dirB = root.appendingPathComponent("2025")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        try "# Notes 2024\n\nFirst year.".write(
            to: dirA.appendingPathComponent("notes.md"),
            atomically: true, encoding: .utf8)
        try "# Notes 2025\n\nSecond year.".write(
            to: dirB.appendingPathComponent("notes.md"),
            atomically: true, encoding: .utf8)

        let (graph, diag) = try AtlasLoader(atlasURL: root).load()
        XCTAssertEqual(diag.mdFilesFound, 2)
        XCTAssertEqual(graph.nodes.count, 2)
        let labels = Set(graph.nodes.values.map(\.label))
        XCTAssertEqual(labels, ["Notes 2024", "Notes 2025"])
    }

    func testGEXFImportHandlesDuplicateAndEmptyLabelsCleanly() throws {
        let root = try makeTempDir("gexf")
        defer { try? FileManager.default.removeItem(at: root) }

        let gexfXML = """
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
              <node id="n1" label="Shared Name">
                <attvalues><attvalue for="0" value="concept"/></attvalues>
              </node>
              <node id="n2" label="Shared Name">
                <attvalues><attvalue for="0" value="concept"/></attvalues>
              </node>
              <node id="n3" label="">
                <attvalues><attvalue for="0" value="event"/></attvalues>
              </node>
            </nodes>
            <edges>
              <edge id="e1" source="n1" target="n2">
                <attvalues><attvalue for="0" value="influences"/></attvalues>
              </edge>
              <edge id="e2" source="n2" target="n3">
                <attvalues><attvalue for="0" value="causes"/></attvalues>
              </edge>
            </edges>
          </graph>
        </gexf>
        """
        let gexfURL = root.appendingPathComponent("sample.gexf")
        try gexfXML.write(to: gexfURL, atomically: true, encoding: .utf8)

        let atlasURL = root.appendingPathComponent("atlas")
        let doc = try GEXFImporter.parse(fileURL: gexfURL)
        let written = try GEXFImporter.writeAtlas(doc, to: atlasURL)
        XCTAssertEqual(written, 3)

        let (graph, _) = try AtlasLoader(atlasURL: atlasURL).load()
        XCTAssertEqual(graph.nodes.count, 3)
        XCTAssertEqual(graph.edges.count, 2)
    }
}
