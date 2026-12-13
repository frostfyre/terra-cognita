import Testing
import SwiftUI
@testable import TerraCognitaKit

/// `reconcilingTypes` is what keeps Atlas Settings + the lens picker
/// in sync with the network actually loaded. Before it, a config-less
/// atlas (e.g. a GEXF import) fell back to the `.default` sample
/// ontology and showed person/concept/… lenses that had nothing to do
/// with the loaded nodes.
@Suite("AtlasConfig type reconciliation")
struct AtlasConfigReconcileTests {

    @Test("no config file → types derived from the network, defaults dropped")
    func derivesFromNetwork() {
        let cfg = AtlasConfig.default.reconcilingTypes(
            presentInNodeTypes: ["gene", "protein"],
            hadExplicitConfig: false)
        #expect(cfg.types.map(\.name).sorted() == ["gene", "protein"])
        // None of the .default sample user-types leak through.
        #expect(!cfg.types.contains { $0.name == "person" })
    }

    @Test("synthetic types (tag/embed/placeholder) appear only when present")
    func syntheticOnlyWhenPresent() {
        let withTag = AtlasConfig.default.reconcilingTypes(
            presentInNodeTypes: ["gene", "tag"],
            hadExplicitConfig: false)
        #expect(withTag.types.contains { $0.name == "tag" })

        let without = AtlasConfig.default.reconcilingTypes(
            presentInNodeTypes: ["gene"],
            hadExplicitConfig: false)
        #expect(!without.types.contains { $0.name == "tag" })
    }

    @Test("authored config keeps declared types and appends undeclared ones")
    func additiveWhenExplicit() {
        let authored = AtlasConfig(
            types: [.init(name: "person", color: .cyan, icon: "person.fill", folder: nil)],
            eras: [],
            extractors: AtlasConfig.Extractors())
        let cfg = authored.reconcilingTypes(
            presentInNodeTypes: ["person", "gene"],
            hadExplicitConfig: true)
        #expect(cfg.types.contains { $0.name == "person" })  // declared, kept
        #expect(cfg.types.contains { $0.name == "gene" })    // undeclared, appended
    }

    @Test("JewelPalette parses and round-trips canonical gemstone names through YAML")
    func jewelPaletteRoundTripsThroughYAML() {
        for swatch in JewelPalette.allSwatches {
            #expect(AtlasConfig.parseColor(swatch.name) == swatch.color)
            #expect(JewelPalette.canonicalName(for: swatch.color) == swatch.name)
        }
        // Default ontology uses jewel tones exclusively.
        let defaultColors = Set(AtlasConfig.default.types.compactMap { JewelPalette.canonicalName(for: $0.color) })
        #expect(defaultColors.contains("sapphire"))
        #expect(defaultColors.contains("topaz"))
        #expect(defaultColors.contains("emerald"))
        #expect(defaultColors.contains("garnet"))
        #expect(defaultColors.contains("ruby"))

        // Serialize → parse preserves gemstone colors identically.
        let yaml = AtlasConfig.default.serialize()
        #expect(yaml.contains("color: sapphire"))
        #expect(yaml.contains("color: emerald"))
        let reparsed = AtlasConfig.parse(yaml: yaml)
        #expect(reparsed?.typeSpec(named: "person")?.color == JewelPalette.sapphire)
        #expect(reparsed?.typeSpec(named: "work")?.color == JewelPalette.ruby)
    }
}
