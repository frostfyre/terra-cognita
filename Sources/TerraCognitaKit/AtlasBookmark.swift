import Foundation

/// Persists the user's chosen atlas folder across app launches.
///
/// Uses security-scoped bookmarks when available (App Sandbox / iOS)
/// and falls back cleanly to standard bookmarks on unsandboxed macOS
/// builds (e.g. `swift run`) so switching between build modes never
/// fails with `NSCocoaErrorDomain Code=259`.
enum AtlasBookmark {
    private static let key = "TerraCognita.vaultBookmark"

    @discardableResult
    static func save(_ url: URL) -> Bool {
        #if os(macOS)
        if let data = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(data, forKey: key)
            return true
        }
        #endif
        do {
            let data = try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(data, forKey: key)
            return true
        } catch {
            print("[AtlasBookmark] save failed: \(error)")
            return false
        }
    }

    static func load() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        #if os(macOS)
        if let url = try? URL(resolvingBookmarkData: data,
                              options: [.withSecurityScope],
                              relativeTo: nil,
                              bookmarkDataIsStale: &stale) {
            if stale { _ = save(url) }
            return url
        }
        #endif
        do {
            let url = try URL(resolvingBookmarkData: data,
                              options: [],
                              relativeTo: nil,
                              bookmarkDataIsStale: &stale)
            if stale { _ = save(url) }
            return url
        } catch {
            // Unresolvable / cross-mode stale bookmark — clear so we don't
            // repeatedly log errors on every launch.
            clear()
            return nil
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
