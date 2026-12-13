import SwiftUI

/// Curated jewel-tone color system tailored for Terra Cognita's deep
/// midnight-obsidian canvas substrate. Rich chroma and controlled luminance
/// let nodes glow like cut gemstones against dark indigo without blowing
/// out to neon.
enum JewelPalette {

    struct Swatch: Identifiable, Equatable {
        let name: String
        let hex: String
        let color: Color
        var id: String { name }
    }

    // MARK: - Core gemstones

    /// Royal sapphire blue (`#2E7DD6`) — people, characters, primary notes.
    static let sapphire    = Color(red: 0.180, green: 0.490, blue: 0.839)
    /// Imperial honey topaz (`#D99B26`) — concepts, ideas, themes.
    static let topaz       = Color(red: 0.851, green: 0.608, blue: 0.149)
    /// Deep luminous emerald (`#1FA37A`) — institutions, places, classes.
    static let emerald     = Color(red: 0.122, green: 0.639, blue: 0.478)
    /// Burnished almandine garnet (`#C84B31`) — events, pivots, alerts.
    static let garnet      = Color(red: 0.784, green: 0.294, blue: 0.192)
    /// Burmese ruby / deep spinel (`#C6336B`) — works, artifacts, creative output.
    static let ruby        = Color(red: 0.776, green: 0.200, blue: 0.420)
    /// Regal violet amethyst (`#8352C4`) — myths, embeds, AI actions.
    static let amethyst    = Color(red: 0.514, green: 0.322, blue: 0.769)
    /// Indicolite lagoon tourmaline (`#1B8E99`) — views, references, framing.
    static let tourmaline  = Color(red: 0.106, green: 0.557, blue: 0.600)
    /// Deep ultramarine lapis lazuli (`#3B59B6`) — factions, dependencies.
    static let lapis       = Color(red: 0.231, green: 0.349, blue: 0.714)
    /// Imperial jade (`#2E9662`) — tags, confirmations, organic growth.
    static let jade        = Color(red: 0.180, green: 0.588, blue: 0.384)
    /// Warm smoky quartz / bronze (`#9E6B43`) — historical artifacts, relics.
    static let smokyQuartz = Color(red: 0.620, green: 0.420, blue: 0.263)
    /// Antique citrine gold (`#E5B23E`) — selection halo, active highlights.
    static let citrine     = Color(red: 0.898, green: 0.698, blue: 0.243)
    /// Cool silvery moonstone (`#748096`) — placeholders, unmaterialized nodes.
    static let moonstone   = Color(red: 0.455, green: 0.502, blue: 0.588)

    // MARK: - Ordered palettes & lookup

    /// All 12 gemstones with canonical YAML names and hex strings.
    static let allSwatches: [Swatch] = [
        Swatch(name: "sapphire",    hex: "#2E7DD6", color: sapphire),
        Swatch(name: "topaz",       hex: "#D99B26", color: topaz),
        Swatch(name: "emerald",     hex: "#1FA37A", color: emerald),
        Swatch(name: "garnet",      hex: "#C84B31", color: garnet),
        Swatch(name: "ruby",        hex: "#C6336B", color: ruby),
        Swatch(name: "amethyst",    hex: "#8352C4", color: amethyst),
        Swatch(name: "tourmaline",  hex: "#1B8E99", color: tourmaline),
        Swatch(name: "lapis",       hex: "#3B59B6", color: lapis),
        Swatch(name: "jade",        hex: "#2E9662", color: jade),
        Swatch(name: "smoky-quartz", hex: "#9E6B43", color: smokyQuartz),
        Swatch(name: "citrine",     hex: "#E5B23E", color: citrine),
        Swatch(name: "moonstone",   hex: "#748096", color: moonstone),
    ]

    /// High-contrast 10-stone rotation for auto-synthesized node types
    /// (e.g. GEXF imports or custom folders without an explicit config).
    static let typeRotation: [Color] = [
        sapphire, topaz, emerald, garnet, ruby,
        amethyst, tourmaline, lapis, jade, smokyQuartz,
    ]

    static func color(named name: String) -> Color? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "sapphire":                  return sapphire
        case "topaz", "amber":            return topaz
        case "emerald":                   return emerald
        case "garnet", "carnelian":       return garnet
        case "ruby", "spinel":            return ruby
        case "amethyst":                  return amethyst
        case "tourmaline":                return tourmaline
        case "lapis":                     return lapis
        case "jade":                      return jade
        case "smoky-quartz", "quartz":    return smokyQuartz
        case "citrine", "gold":           return citrine
        case "moonstone":                 return moonstone
        default:                          return nil
        }
    }

    static func canonicalName(for color: Color) -> String? {
        allSwatches.first(where: { $0.color == color })?.name
    }
}
