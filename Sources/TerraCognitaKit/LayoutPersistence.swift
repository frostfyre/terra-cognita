import Foundation
import CoreGraphics

/// Snapshot of the canvas view state that survives across launches.
///
/// We persist two things:
///   - The force-directed layout result (so the second launch doesn't have
///     to recompute it and the graph reads the same), including any
///     user-dragged positions which are written into `positions` directly.
///   - Scale + offset (so the user returns to where they were looking).
struct PersistedLayout: Codable, Equatable {
    var positions: [String: Point] = [:]
    var scale: Double = 1
    var offsetX: Double = 0
    var offsetY: Double = 0
    /// Which layout algorithm produced `positions`. Optional so older
    /// `layout.json` files (which predate this field) still decode —
    /// the canvas defaults to `.forceDirected` when it's nil.
    var algorithm: LayoutAlgorithm? = nil
    /// Whether the no-overlap post-pass is enabled for this atlas.
    /// Optional for forward compatibility with older snapshots.
    var noOverlap: Bool? = nil
    /// Selection-highlight radius in BFS hops (1...4). Different atlas
    /// densities want different defaults. Optional for older snapshots.
    var highlightDepth: Int? = nil
    /// Matches `ForceDirectedLayout.tuningVersion` so physics upgrades
    /// cleanly recompute cached force-directed layouts once.
    var tuningVersion: Int? = nil

    struct Point: Codable, Equatable {
        var x: Double
        var y: Double
        init(_ p: CGPoint) {
            self.x = Double(p.x); self.y = Double(p.y)
        }
        var cg: CGPoint { CGPoint(x: x, y: y) }
    }

    var cgPositions: [String: CGPoint] {
        positions.mapValues(\.cg)
    }
}

/// File-backed load/save for `PersistedLayout`. Stored per-atlas under
/// `~/Library/Application Support/AppFocus/layout-<hash>.json` (keeping
/// the original "AppFocus" folder so existing user data survives the
/// project rename to Terra Cognita). Passing `atlasURL: nil` falls back
/// to the legacy global `layout.json` file.
enum LayoutPersistence {
    private static var baseDirectory: URL? {
        let fm = FileManager.default
        guard let appSupport = try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let dir = appSupport.appendingPathComponent("AppFocus", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Stable FNV-1a 64-bit hex fingerprint for an atlas directory URL so
    /// each atlas (and each multi-window scene) gets its own persisted
    /// layout snapshot without overwriting other atlases.
    static func key(for atlasURL: URL?) -> String? {
        guard let atlasURL else { return nil }
        let path = atlasURL.standardizedFileURL.path
        guard !path.isEmpty else { return nil }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    private static func fileURL(for atlasURL: URL?, in directory: URL? = nil) -> URL? {
        guard let dir = directory ?? baseDirectory else { return nil }
        if let k = key(for: atlasURL) {
            return dir.appendingPathComponent("layout-\(k).json")
        }
        return dir.appendingPathComponent("layout.json")
    }

    static func load(for atlasURL: URL? = nil, in directory: URL? = nil) -> PersistedLayout? {
        if let url = fileURL(for: atlasURL, in: directory),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PersistedLayout.self, from: data) {
            return decoded
        }
        // Backward-compatible migration fallback: check legacy global layout.json
        // when no per-atlas snapshot exists yet.
        if atlasURL != nil,
           let legacy = fileURL(for: nil, in: directory),
           let data = try? Data(contentsOf: legacy) {
            return try? JSONDecoder().decode(PersistedLayout.self, from: data)
        }
        return nil
    }

    static func save(_ snapshot: PersistedLayout, for atlasURL: URL? = nil, in directory: URL? = nil) {
        guard let url = fileURL(for: atlasURL, in: directory),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    static func clear(for atlasURL: URL? = nil, in directory: URL? = nil) {
        if let url = fileURL(for: atlasURL, in: directory) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
