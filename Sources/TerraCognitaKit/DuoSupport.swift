import SwiftUI

/// Foldable posture state for Apple's iPhone Duo (and compatible
/// dual-screen / hinged devices on iOS 27.1+). Always `.unavailable`
/// on macOS, standard iPhones, iPads, and iOS < 27.1.
enum DuoPosture: Equatable, Sendable {
    case unavailable
    case closed
    case partiallyOpen(angleDegrees: Double)
    case fullyOpen

    /// True when the user is viewing the unfolded inner display
    /// (either partially folded in book/tabletop pose or flat open).
    var isInnerDisplay: Bool {
        switch self {
        case .partiallyOpen, .fullyOpen: return true
        case .unavailable, .closed:      return false
        }
    }

    /// True when the hinge is actively bent (book or tabletop pose)
    /// and content should avoid straddling the crease.
    var isPartiallyFolded: Bool {
        if case .partiallyOpen = self { return true }
        return false
    }
}

/// Snapshot of the active viewport's fold/division geometry so the
/// canvas camera framing, radial menus, and overlays can stay clear
/// of an active hinge crease and never clip on the compact cover screen.
struct DuoLayoutGeometry: Equatable, Sendable {
    /// Active hinge/division region in local view coordinates, if any.
    var divisionRect: CGRect?
    /// Active display occlusion regions (e.g. iPhone Duo corner camera / status stack).
    var occlusionRects: [CGRect] = []
    var posture: DuoPosture

    static let none = DuoLayoutGeometry(divisionRect: nil, posture: .unavailable)

    /// Extract the active division and occlusion regions (if any) from a
    /// SwiftUI `GeometryProxy`. Safe to call on all OS versions.
    static func capture(from geo: GeometryProxy,
                        posture: DuoPosture) -> DuoLayoutGeometry {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            let activeDivision = geo
                .reservedRegions(kind: .division)
                .first(where: \.isActive)
            let activeOcclusions = geo
                .reservedRegions(kind: .occlusion)
                .filter(\.isActive)
                .map(\.frame)
            return DuoLayoutGeometry(
                divisionRect: activeDivision?.frame,
                occlusionRects: activeOcclusions,
                posture: posture
            )
        }
        #endif
        return DuoLayoutGeometry(divisionRect: nil, posture: posture)
    }

    /// The unobstructed sub-rect to bias camera framing toward when
    /// the device is partially folded across a hinge crease (book pose
    /// or tabletop/laptop pose) and the canvas spans both halves.
    /// Returns the full viewport rect whenever no active fold crease
    /// splits the canvas.
    func primaryFramingRect(in size: CGSize) -> CGRect {
        let full = CGRect(origin: .zero, size: size)
        guard posture.isPartiallyFolded,
              let div = divisionRect,
              div.width > 0 || div.height > 0 else {
            return full
        }

        // Vertical crease (book pose): pick the wider side, defaulting
        // to the leading half so the selected node + label sit cleanly
        // on one flat page rather than across the fold.
        if div.height >= div.width {
            let leftWidth = max(0, div.minX)
            let rightWidth = max(0, size.width - div.maxX)
            if leftWidth >= 140 && leftWidth >= rightWidth {
                return CGRect(x: 0, y: 0, width: leftWidth, height: size.height)
            } else if rightWidth >= 140 {
                return CGRect(x: div.maxX, y: 0, width: rightWidth, height: size.height)
            }
            return full
        }

        // Horizontal crease (tabletop / laptop pose): prefer the upper
        // angled display half for viewing the graph.
        let topHeight = max(0, div.minY)
        let bottomHeight = max(0, size.height - div.maxY)
        if topHeight >= 140 {
            return CGRect(x: 0, y: 0, width: size.width, height: topHeight)
        } else if bottomHeight >= 140 {
            return CGRect(x: 0, y: div.maxY, width: size.width, height: bottomHeight)
        }
        return full
    }

    /// Clamp a floating radial wheel center so all satellites remain
    /// tappable inside the viewport (crucial on iPhone Duo's compact
    /// outer cover display) AND nudge away from an active hinge crease.
    func clampRadialCenter(_ center: CGPoint,
                           wheelRadius: CGFloat,
                           in size: CGSize,
                           safeArea: EdgeInsets) -> CGPoint {
        guard size.width > 0, size.height > 0 else { return center }

        let marginX = min(wheelRadius, size.width * 0.42)
        let marginY = min(wheelRadius, size.height * 0.42)
        let minX = safeArea.leading + marginX
        let maxX = max(minX, size.width - safeArea.trailing - marginX)
        let minY = safeArea.top + 44 + marginY
        let maxY = max(minY, size.height - safeArea.bottom - marginY)

        var x = min(max(center.x, minX), maxX)
        var y = min(max(center.y, minY), maxY)

        // If a hinge division intersects the wheel's footprint, shift
        // the anchor to the side the user pressed on so satellites
        // don't straddle the crease.
        if let div = divisionRect {
            let clearance = wheelRadius * 0.85
            if div.height >= div.width {
                // Vertical hinge
                let divCenter = div.midX
                if abs(x - divCenter) < clearance + div.width * 0.5 {
                    if center.x <= divCenter {
                        x = max(minX, div.minX - clearance)
                    } else {
                        x = min(maxX, div.maxX + clearance)
                    }
                }
            } else {
                // Horizontal hinge
                let divCenter = div.midY
                if abs(y - divCenter) < clearance + div.height * 0.5 {
                    if center.y <= divCenter {
                        y = max(minY, div.minY - clearance)
                    } else {
                        y = min(maxY, div.maxY + clearance)
                    }
                }
            }
        }

        // Nudge clear of any active display occlusion regions (such as
        // iPhone Duo's upper-right camera + vertical status column).
        for rect in occlusionRects where rect.width > 0 && rect.height > 0 {
            let wheelBox = CGRect(
                x: x - wheelRadius,
                y: y - wheelRadius,
                width: wheelRadius * 2,
                height: wheelRadius * 2
            )
            guard wheelBox.intersects(rect) else { continue }
            var candidates: [CGPoint] = []
            let leftX = rect.minX - wheelRadius
            if leftX >= minX { candidates.append(CGPoint(x: leftX, y: y)) }
            let rightX = rect.maxX + wheelRadius
            if rightX <= maxX { candidates.append(CGPoint(x: rightX, y: y)) }
            let aboveY = rect.minY - wheelRadius
            if aboveY >= minY { candidates.append(CGPoint(x: x, y: aboveY)) }
            let belowY = rect.maxY + wheelRadius
            if belowY <= maxY { candidates.append(CGPoint(x: x, y: belowY)) }
            if let best = candidates.min(by: {
                hypot($0.x - x, $0.y - y) < hypot($1.x - x, $1.y - y)
            }) {
                x = best.x
                y = best.y
            }
        }

        return CGPoint(x: x, y: y)
    }
}

/// Observes `DeviceHingeContext` on iOS 27.1+ (iPhone Duo) and writes
/// the simplified `DuoPosture` into a binding. No-op on macOS and
/// earlier iOS versions.
struct DuoHingeObserver: ViewModifier {
    @Binding var posture: DuoPosture

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, newContext in
                guard let hinge = newContext.hinge else {
                    posture = .unavailable
                    return
                }
                switch hinge.status {
                case .closed:
                    posture = .closed
                case .partiallyOpen:
                    posture = .partiallyOpen(angleDegrees: hinge.angle.degrees)
                case .fullyOpen:
                    posture = .fullyOpen
                default:
                    posture = .unavailable
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Adaptive primary/secondary layout container that uses iOS 27.1's
/// fold-aware `ArrangementView` on iPhone Duo's inner display so the
/// graph canvas and node inspector split cleanly across the physical
/// hinge (side-by-side in book pose, top-and-bottom in tabletop pose).
///
/// Falls back to:
///   • Detent `.sheet` on compact iPhone / iPhone Duo outer screen
///   • `.inspector(isPresented:)` side panel on iPad regular width & macOS
///   • Trailing glass side panel on Apple Vision Pro (`visionOS`)
struct DuoAdaptiveWorkspace<Primary: View, Secondary: View>: View {
    @Binding var inspectorVisible: Bool
    let useSheet: Bool
    let duoPosture: DuoPosture
    @ViewBuilder var primary: () -> Primary
    @ViewBuilder var secondary: () -> Secondary

    static func sheetBinding(isPresented: Binding<Bool>, useSheet: Bool) -> Binding<Bool> {
        Binding(
            get: { useSheet && isPresented.wrappedValue },
            set: { newValue in
                if useSheet {
                    isPresented.wrappedValue = newValue
                }
            }
        )
    }

    static func panelBinding(isPresented: Binding<Bool>, useSheet: Bool) -> Binding<Bool> {
        Binding(
            get: { !useSheet && isPresented.wrappedValue },
            set: { newValue in
                if !useSheet {
                    isPresented.wrappedValue = newValue
                }
            }
        )
    }

    private var sheetPresented: Binding<Bool> {
        Self.sheetBinding(isPresented: $inspectorVisible, useSheet: useSheet)
    }

    private var panelPresented: Binding<Bool> {
        Self.panelBinding(isPresented: $inspectorVisible, useSheet: useSheet)
    }

    var body: some View {
        #if os(iOS)
        if #available(iOS 27.1, *), duoPosture.isInnerDisplay {
            ArrangementView {
                primary()
            } secondary: {
                if inspectorVisible {
                    secondary()
                        .background(Color(uiColor: .systemBackground))
                        .splitArrangementLayoutSize(
                            minWidth: 280, idealWidth: 360, maxWidth: 480,
                            minHeight: 220, idealHeight: 340, maxHeight: 460
                        )
                } else {
                    EmptyView()
                }
            }
            .arrangementViewStyle(.split)
        } else {
            standardLayout
        }
        #else
        standardLayout
        #endif
    }

    @ViewBuilder
    private var standardLayout: some View {
        #if os(visionOS)
        HStack(spacing: 0) {
            primary()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if panelPresented.wrappedValue {
                Divider()
                secondary()
                    .frame(width: 380)
                    .frame(maxHeight: .infinity)
                    .background(.regularMaterial)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: panelPresented.wrappedValue)
        .sheet(isPresented: sheetPresented) {
            secondary()
        }
        #else
        primary()
            .sheet(isPresented: sheetPresented) {
                secondary()
                #if os(iOS)
                    // Three detents — a small "peek" so the canvas stays
                    // visible behind it, plus the standard medium/large.
                    .presentationDetents([.fraction(0.28), .medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationContentInteraction(.scrolls)
                #endif
            }
            .inspector(isPresented: panelPresented) {
                secondary()
                    .inspectorColumnWidth(min: 280, ideal: 360, max: 520)
            }
        #endif
    }
}
