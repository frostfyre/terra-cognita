import Foundation
import CoreGraphics

/// Shared screen-space math for the high-speed Metal renderer and its
/// SwiftUI overlays. The GPU shader, the hit-testing code, and every
/// overlay (labels, halo, hover ring, puff, hero images, bridge
/// rings) must agree on three things for the composite to read as
/// one surface:
///
///   1. the world → screen projection (including the depth-aware
///      parallax pan the Canvas path established),
///   2. the soft zoom-coupled node radius (`sqrt(scale)` clamp), and
///   3. the per-node depth size multiplier.
///
/// Keep the formulas here in lockstep with `GraphShaderSource`'s
/// `parallaxCorrection` / `zoomCoupledWorldRadius`.
struct GraphProjection {
    var camera: GraphRenderer.Camera
    var viewSize: CGSize

    /// Parallax factor for a node at era depth `d` (0 = deep past,
    /// 1 = present). Foreground tracks the pan 1:1, the deepest
    /// layer at ~55% — mirrors `GraphCanvasView.parallax(_:)`.
    static func parallaxFactor(depth: Double) -> CGFloat {
        CGFloat(0.55 + 0.45 * depth)
    }

    /// Depth size cue — older-era nodes shrink slightly. Mirrors
    /// the Canvas path's `depthSizeMul`.
    static func depthSizeMultiplier(depth: Double) -> CGFloat {
        0.85 + 0.35 * CGFloat(depth)
    }

    /// Soft zoom coupling for node radii: screen radius = world
    /// radius × clamp(sqrt(scale), 0.55, 1.9). Keeps small details
    /// legible zoomed out and stops hubs dominating zoomed in.
    var zoomFactor: CGFloat {
        min(1.9, max(0.55, sqrt(camera.scale)))
    }

    /// Project a world point to screen, applying the depth parallax.
    /// Does NOT include the per-frame drift wobble — callers that
    /// need to sit on the wobbling disc add
    /// `GraphDrift.offset(seed:time:)` themselves.
    func screenPoint(world: CGPoint, depth: Double) -> CGPoint {
        let pf = Self.parallaxFactor(depth: depth)
        return CGPoint(
            x: viewSize.width / 2 + world.x * camera.scale + camera.tx * pf,
            y: viewSize.height / 2 + world.y * camera.scale + camera.ty * pf)
    }

    /// Inverse projection at foreground parallax (pf = 1) — same
    /// convention as the Canvas path's `worldPoint(at:size:)`: taps
    /// and spawn points live on the foreground plane.
    func worldPoint(screen: CGPoint) -> CGPoint {
        CGPoint(
            x: (screen.x - viewSize.width / 2 - camera.tx) / camera.scale,
            y: (screen.y - viewSize.height / 2 - camera.ty) / camera.scale)
    }

    /// On-screen radius for a node disc: world radius × depth size
    /// cue × zoom coupling. Matches what the GPU draws, so hit
    /// areas and overlay rings land where the eye expects.
    func screenRadius(worldRadius: CGFloat, depth: Double) -> CGFloat {
        worldRadius * Self.depthSizeMultiplier(depth: depth) * zoomFactor
    }

    /// Proportionally rescale `(scale, tx, ty)` when the canvas
    /// transitions between window or screen sizes (macOS live resize,
    /// fullscreen toggle, inspector sidebar toggle, iPad Split View,
    /// or iPhone Duo fold ↔ unfold).
    ///
    /// Multiplying `scale`, `tx`, and `ty` by the same factor `k`
    /// keeps the exact same world point centered AND keeps the same
    /// fraction of the graph filling the viewport — preventing awkward
    /// clipping when shrinking or tiny postage-stamp framing when
    /// expanding.
    static func scaledCamera(
        _ camera: GraphRenderer.Camera,
        from oldSize: CGSize,
        to newSize: CGSize,
        minScale: CGFloat,
        maxScale: CGFloat
    ) -> GraphRenderer.Camera {
        guard oldSize.width >= 100, oldSize.height >= 100,
              newSize.width >= 100, newSize.height >= 100 else {
            return camera
        }
        let oldArea = oldSize.width * oldSize.height
        let newArea = newSize.width * newSize.height
        guard oldArea > 0, newArea > 0 else { return camera }
        let ratio = sqrt(newArea / oldArea)
        guard ratio.isFinite, abs(ratio - 1.0) > 0.002 else { return camera }

        let targetScale = max(minScale, min(maxScale, camera.scale * ratio))
        let applied = targetScale / max(camera.scale, 0.0001)
        return GraphRenderer.Camera(
            tx: camera.tx * applied,
            ty: camera.ty * applied,
            scale: targetScale
        )
    }

    /// Compute the camera that frames every point in `points` inside
    /// `duoGeo.primaryFramingRect(in: viewSize)` with comfortable chrome
    /// padding, keeping the scale within `[minScale, maxScale]`.
    static func framingCamera(
        for points: [CGPoint],
        in viewSize: CGSize,
        duoGeo: DuoLayoutGeometry = DuoLayoutGeometry(divisionRect: nil, posture: .unavailable),
        minScale: CGFloat = 0.002,
        maxScale: CGFloat = 2.2
    ) -> GraphRenderer.Camera? {
        guard viewSize.width > 0, viewSize.height > 0, !points.isEmpty else { return nil }
        var minX = points[0].x, maxX = points[0].x
        var minY = points[0].y, maxY = points[0].y
        for p in points {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        let centerWorld = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        let widthWorld = max(maxX - minX, 1)
        let heightWorld = max(maxY - minY, 1)

        let framingRect = duoGeo.primaryFramingRect(in: viewSize)
        let inset: CGFloat = min(160, min(framingRect.width, framingRect.height) * 0.22)
        let availableWidth = max(framingRect.width - inset * 2, 160)
        let availableHeight = max(framingRect.height - inset * 2, 160)

        let candidate = min(availableWidth / widthWorld, availableHeight / heightWorld)
        let targetScale = max(minScale, min(candidate, maxScale))

        let biasX = framingRect.midX - viewSize.width / 2
        let biasY = framingRect.midY - viewSize.height / 2

        return GraphRenderer.Camera(
            tx: biasX - centerWorld.x * targetScale,
            ty: biasY - centerWorld.y * targetScale,
            scale: targetScale
        )
    }
}

// MARK: - Float-space desaturation

/// Reduce an RGB color's saturation by `amount` (0 = unchanged,
/// 1 = gray) without any UIColor/NSColor allocation — the Metal
/// extraction path calls this once per node per rebuild. RGB → HSV,
/// scale S, back. Mirrors the Canvas path's
/// `Color.desaturated(by:)` (which goes through HSB on the
/// platform color type).
func desaturatedRGB(_ rgb: (Float, Float, Float),
                    by amount: Float) -> (Float, Float, Float) {
    guard amount > 0 else { return rgb }
    let (r, g, b) = rgb
    let maxC = max(r, max(g, b))
    let minC = min(r, min(g, b))
    let delta = maxC - minC
    guard maxC > 0, delta > 0 else { return rgb }   // gray already

    var h: Float
    if maxC == r {
        h = (g - b) / delta
        if h < 0 { h += 6 }
    } else if maxC == g {
        h = (b - r) / delta + 2
    } else {
        h = (r - g) / delta + 4
    }
    h /= 6

    let s = (delta / maxC) * (1 - min(1, max(0, amount)))
    let v = maxC

    let i = floor(h * 6)
    let f = h * 6 - i
    let p = v * (1 - s)
    let q = v * (1 - f * s)
    let t = v * (1 - (1 - f) * s)
    switch Int(i) % 6 {
    case 0: return (v, t, p)
    case 1: return (q, v, p)
    case 2: return (p, v, t)
    case 3: return (p, q, v)
    case 4: return (t, p, v)
    default: return (v, p, q)
    }
}
