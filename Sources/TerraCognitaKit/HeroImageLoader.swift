import Foundation
import ImageIO
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Resolves + decodes a node's hero image. Shared by both renderers
/// (the Canvas draw pass and the Metal path's hero-image overlay) so
/// the lookup rules stay identical: filename relative to the node's
/// directory first, then the atlas root, then a recursive basename
/// search ONLY on miss (Obsidian doesn't require a path when the
/// filename is unique).
///
/// Decodes via ImageIO thumbnail downsampling (`maxPixelSize`) so
/// 12–48 MP camera photos don't consume tens of megabytes of RAM for
/// a ≤ 64 pt node disc.
enum HeroImageLoader {
    /// Maximum pixel dimension for decoded node hero discs (64 pt × 3× = 192 px,
    /// rounded up to 256 px for crisp zoom headroom).
    static let defaultMaxPixelSize: Int = 256

    /// Resolve the on-disk URL for `filename` without performing a recursive
    /// walk unless both direct paths miss.
    nonisolated static func resolveURL(named filename: String,
                                       near nodeDir: URL,
                                       atlas: URL?) -> URL? {
        let fm = FileManager.default
        let directNode = nodeDir.appendingPathComponent(filename)
        if fm.fileExists(atPath: directNode.path) {
            return directNode
        }
        if let atlas {
            let directAtlas = atlas.appendingPathComponent(filename)
            if fm.fileExists(atPath: directAtlas.path) {
                return directAtlas
            }
            // Fallback: recursive basename search ONLY when direct lookup misses.
            let basename = (filename as NSString).lastPathComponent
            if let enumerator = fm.enumerator(
                at: atlas,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                while let next = enumerator.nextObject() as? URL {
                    if next.lastPathComponent == basename {
                        return next
                    }
                }
            }
        }
        return nil
    }

    /// Cross-platform load: downsampled CGImage wrapped in NSImage/UIImage.
    ///
    /// iOS sandboxes file access through security-scoped resources —
    /// the atlas URL came from the document picker / bookmark and
    /// must be bracketed before any file inside it is readable.
    /// macOS treats this as a no-op for non-sandboxed apps.
    nonisolated static func load(named filename: String,
                                 near nodeDir: URL,
                                 atlas: URL?,
                                 maxPixelSize: Int = defaultMaxPixelSize) async -> Image? {
        let didStart = atlas?.startAccessingSecurityScopedResource() ?? false
        defer {
            if didStart { atlas?.stopAccessingSecurityScopedResource() }
        }
        guard let url = resolveURL(named: filename, near: nodeDir, atlas: atlas) else {
            return nil
        }
        if let cgImage = decodeThumbnail(at: url, maxPixelSize: maxPixelSize) {
            #if canImport(AppKit)
            let ns = NSImage(cgImage: cgImage,
                             size: NSSize(width: cgImage.width, height: cgImage.height))
            return Image(nsImage: ns)
            #elseif canImport(UIKit)
            return Image(uiImage: UIImage(cgImage: cgImage))
            #endif
        }
        // Fallback if ImageIO couldn't thumbnail (e.g. vector/PDF asset).
        #if canImport(AppKit)
        if let ns = NSImage(contentsOf: url) {
            return Image(nsImage: ns)
        }
        #elseif canImport(UIKit)
        if let ui = UIImage(contentsOfFile: url.path) {
            return Image(uiImage: ui)
        }
        #endif
        return nil
    }

    /// Downsample an image directly from disk using ImageIO without decoding
    /// the full-resolution bitmap into memory.
    nonisolated static func decodeThumbnail(at url: URL,
                                            maxPixelSize: Int) -> CGImage? {
        let sourceOpts: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
    }
}
