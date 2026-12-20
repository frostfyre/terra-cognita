import SwiftUI

/// Top-level view composition — main `canvasStack` (canvas +
/// radial overlays + banners), the `topBar` toolbar, the Atlas
/// menu, sub-bars (duplicate banner, load status pill, search
/// overlay), the inspector content closure, and the hidden
/// keyboard-shortcut catchers we keep alive after the toolbar
/// collapse removed their visible buttons. Pure layout / chrome;
/// no behaviour lives here that isn't covered by the body.
extension GraphView {

    /// Top-chrome insets derived from iOS 27.1+ `ReservedRegion`s
    /// (such as the iPhone Duo's upper-corner camera + vertical status
    /// stack, where `safeAreaInsets.top` is 0 because the status bar
    /// docks vertically below the camera cutout).
    struct TopChromeOcclusion: Equatable {
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
        var top: CGFloat = 0
        var hasSideSystemBar: Bool = false

        var useFloatingCapsule: Bool {
            hasSideSystemBar || leading > 0 || trailing > 0
        }
    }

    static func topChromeOcclusion(in geo: GeometryProxy) -> TopChromeOcclusion {
        var result = TopChromeOcclusion()
        if geo.safeAreaInsets.trailing > 44 || geo.safeAreaInsets.leading > 44 {
            result.hasSideSystemBar = true
        }
        if #available(iOS 27.1, macOS 27.1, visionOS 27.1, tvOS 27.1, *) {
            let width = geo.size.width
            guard width > 0 else { return result }
            for region in geo.reservedRegions(kind: .occlusion) where region.isActive {
                let f = region.frame
                guard f.minY < 72, f.maxY > 0 else { continue }
                if f.minX > width * 0.45 {
                    result.trailing = max(result.trailing, max(0, width - f.minX + 8))
                } else if f.maxX < width * 0.55 {
                    result.leading = max(result.leading, max(0, f.maxX + 8))
                } else {
                    result.top = max(result.top, max(0, f.maxY + 6))
                }
            }
        }
        return result
    }

    /// Main canvas stack — extracted from `body` so the chained
    /// modifier list outside it doesn't have to be type-checked in
    /// one expression. Layered top-to-bottom: graph canvas, radial
    /// menu (when armed), top bar, banners, and the invisible
    /// escape-catcher.
    @ViewBuilder
    var canvasStack: some View {
        GeometryReader { canvasGeo in
        let occlusion = Self.topChromeOcclusion(in: canvasGeo)
        ZStack(alignment: .top) {
            // Root substrate. Without this, the very first SwiftUI
            // frame on macOS shows the NSWindow's default light
            // background, and on iOS there's a perceptible white
            // gap between the launch storyboard ending and the
            // SwiftUI scene rendering. Painting the same deep
            // midnight that `LoadingScreen` uses as its gradient
            // top means the substrate is dark from frame zero.
            LoadingScreen.substrate
                .ignoresSafeArea()

            Group {
                if useMetalRenderer {
                    // High-speed Metal renderer (default). Bulk geometry
                    // on the GPU, halos & labels in a single consolidated
                    // Canvas overlay. Reacts to `store.renderRevision`
                    // and `filterRevision` in-place without tearing down
                    // `MTKView` or reallocating GPU state.
                    GraphMetalView(
                        store: store,
                        selectedNodeID: $selectedNodeID,
                        pendingNewNode: $pendingNewNode,
                        visibleNodeFilter: visibleFilter,
                        filterRevision: filterRevision,
                        onLongPressEmptyWorld: { worldPoint, screenPoint in
                            radialTarget = nil
                            globalRadial = GlobalRadialTarget(
                                world: worldPoint, screen: screenPoint)
                        },
                        onLongPressNode: { nodeID, screenPoint in
                            globalRadial = nil
                            radialTarget = RadialTarget(nodeID: nodeID, point: screenPoint)
                        },
                        frameAllPulse: $frameAllPulse,
                        layoutAlgorithm: $layoutAlgorithm,
                        noOverlap: $noOverlap,
                        layoutRequest: $layoutRequest,
                        highlightDepth: $highlightDepth,
                        connectingFromID: $connectingFromID,
                        onConnectDropEmpty: { sourceID, worldPoint in
                            composerSpawnWorld = worldPoint
                            composerSeedID = sourceID
                            activeSheet = .addNode
                        },
                        bridgeNodeIDs: bridgeNodeIDs,
                        duoPosture: duoPosture,
                        isObscured: store.loadingCaption != nil || activeSheet == .templatePicker,
                        onMetalUnavailable: { useMetalRenderer = false }
                    )
                } else {
                    GraphCanvasView(
                        store: store,
                        selectedNodeID: $selectedNodeID,
                        pendingNewNode: $pendingNewNode,
                        visibleNodeFilter: visibleFilter,
                        onLongPressEmptyWorld: { worldPoint, screenPoint in
                            radialTarget = nil
                            globalRadial = GlobalRadialTarget(
                                world: worldPoint, screen: screenPoint)
                        },
                        onLongPressNode: { nodeID, screenPoint in
                            globalRadial = nil
                            radialTarget = RadialTarget(nodeID: nodeID, point: screenPoint)
                        },
                        frameAllPulse: $frameAllPulse,
                        layoutAlgorithm: $layoutAlgorithm,
                        noOverlap: $noOverlap,
                        layoutRequest: $layoutRequest,
                        highlightDepth: $highlightDepth,
                        connectingFromID: $connectingFromID,
                        onConnectDropEmpty: { sourceID, worldPoint in
                            composerSpawnWorld = worldPoint
                            composerSeedID = sourceID
                            activeSheet = .addNode
                        },
                        bridgeNodeIDs: bridgeNodeIDs
                    )
                    // Canvas fallback remounts on `renderRevision` to
                    // flush cached SwiftUI GraphicsContext state cleanly.
                    .id(store.renderRevision)
                }
            }
            // Fade the current atlas out while the New Atlas sheet
            // is up so the user is building a fresh map against the
            // substrate, not visually mixing it with the loaded
            // graph behind. Returns smoothly if they cancel.
            .opacity(activeSheet == .templatePicker ? 0.0 : 1.0)
            .animation(.easeInOut(duration: 0.35),
                       value: activeSheet == .templatePicker)

            // Both radials fade + shrink back toward their anchor on
            // dismiss. `duoPosture` keeps wheels off active hinge creases
            // and inside narrow cover-screen bounds.
            if let target = radialTarget,
               let node = store.graph.nodes[target.nodeID] {
                RadialMenu(
                    center: target.point,
                    actions: radialActions(for: node),
                    duoPosture: duoPosture,
                    onCancel: { withAnimation(.easeOut(duration: 0.18)) { radialTarget = nil } }
                )
                .transition(.scale(scale: 0.55, anchor: .center)
                    .combined(with: .opacity))
            }

            if let target = globalRadial {
                RadialMenu(
                    center: target.screen,
                    actions: globalRadialActions(at: target),
                    duoPosture: duoPosture,
                    onCancel: { withAnimation(.easeOut(duration: 0.18)) { globalRadial = nil } }
                )
                .transition(.scale(scale: 0.55, anchor: .center)
                    .combined(with: .opacity))
            }

            topBar(occlusion: occlusion)
                .environment(\.colorScheme, .dark)

            if !duplicateClusters.isEmpty && !dupeBannerDismissed {
                duplicateBanner
                    .environment(\.colorScheme, .dark)
            }

            if !store.loadStatus.isEmpty {
                loadStatusPill
                    .environment(\.colorScheme, .dark)
            }

            if showingSearch {
                searchOverlay
                    .environment(\.colorScheme, .dark)
            }

            if let caption = store.loadingCaption {
                LoadingScreen(caption: caption)
                    .transition(.opacity)
                    .zIndex(1000)
            }

            if let sourceID = connectingFromID,
               let source = store.graph.nodes[sourceID] {
                connectModeBanner(sourceLabel: source.label)
                    .environment(\.colorScheme, .dark)
            }

            // Escape: cancel connect mode if armed, otherwise clear
            // the selection. Two separate hidden buttons so SwiftUI
            // can bind the shortcut to whichever is mounted —
            // connect-mode takes priority because Escape's primary
            // meaning while it's armed is "back out of this gesture."
            if connectingFromID != nil {
                Button("") { connectingFromID = nil }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0)
                    .frame(width: 0, height: 0)
            } else if selectedNodeID != nil {
                Button("") { selectedNodeID = nil }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }

            hiddenShortcuts
        }
        }
    }

    @ViewBuilder
    var duplicateBanner: some View {
        VStack {
            Spacer().frame(height: 48)
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.bubble")
                    .foregroundStyle(.orange)
                Text("\(duplicateClusters.count) duplicate cluster\(duplicateClusters.count == 1 ? "" : "s") detected")
                    .font(.caption)
                Spacer()
                Button("Review") {
                    activeSheet = .duplicateReview
                    dupeBannerDismissed = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.orange)
                Button {
                    dupeBannerDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12)
            Spacer()
        }
    }

    /// Top-of-canvas banner shown while Connect mode is armed.
    /// Tells the user which node they're connecting from and how
    /// to cancel. Sits just under `topBar` so it's discoverable
    /// without obscuring the canvas content underneath.
    @ViewBuilder
    func connectModeBanner(sourceLabel: String) -> some View {
        VStack {
            Spacer().frame(height: 48)
            HStack(spacing: 8) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    .foregroundStyle(.yellow)
                Text("Connect from")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(sourceLabel)
                    .font(.caption.weight(.semibold))
                Text("· tap a node, or empty canvas for a new one")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    connectingFromID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Cancel connect")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.thinMaterial,
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(.yellow.opacity(0.4), lineWidth: 1)
            )
            .padding(.horizontal, 12)
            Spacer()
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    @ViewBuilder
    var loadStatusPill: some View {
        VStack {
            Spacer()
            HStack {
                HStack(spacing: 6) {
                    Text(store.loadStatus)
                        .font(.caption)
                    Button {
                        store.loadStatus = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                }
                .padding(6)
                .background(.thinMaterial,
                            in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
                Spacer()
            }
        }
    }

    @ViewBuilder
    var searchOverlay: some View {
        VStack {
            Spacer().frame(height: 56)
            NodeSearchView(store: store) { chosen in
                if let id = chosen { selectedNodeID = id }
                showingSearch = false
            }
            Spacer()
        }
        .transition(.opacity)
    }

    /// Collapsed top toolbar — high-frequency only. Lens / Add /
    /// Layout / Fit / Private moved to the canvas radial wheels
    /// (long-press blank for the global wheel, long-press a node
    /// for the per-node one). What stays here is navigation + the
    /// affordances the user wants at the periphery while reading:
    /// back / forward, mode, atlas, find, inspector.
    /// True on compact-width viewports (standard iPhones and iPhone Duo's
    /// folded outer cover display) so toolbar controls stay crisp and
    /// uncrowded, expanding back to full text labels when unfolded.
    private var isCompactToolbar: Bool {
        #if os(iOS) || os(visionOS)
        return hSizeClass == .compact
        #else
        return false
        #endif
    }

    @ViewBuilder
    func topBar(occlusion: TopChromeOcclusion) -> some View {
        let barRow = HStack(spacing: isCompactToolbar ? 6 : 8) {
            HStack(spacing: 2) {
                Button {
                    navigateBack()
                } label: {
                    Image(systemName: "chevron.backward")
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!navigation.canGoBack)
                .help("Back (⌘[)")

                Button {
                    navigateForward()
                } label: {
                    Image(systemName: "chevron.forward")
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!navigation.canGoForward)
                .help("Forward (⌘])")
            }
            if !isCompactToolbar {
                modePill
            }
            Spacer()
            atlasMenu

            Button {
                frameAllPulse &+= 1
            } label: {
                if isCompactToolbar {
                    Label("Fit", systemImage: "viewfinder")
                        .labelStyle(.iconOnly)
                } else {
                    Label("Fit", systemImage: "viewfinder")
                        .labelStyle(.iconOnly)
                }
            }
            .keyboardShortcut("0", modifiers: .command)
            .help(selectedNodeID != nil
                  ? "Frame selected neighborhood (⌘0)"
                  : "Frame entire graph to view (⌘0)")

            Button {
                showingSearch = true
            } label: {
                if isCompactToolbar {
                    Label("Find", systemImage: "magnifyingglass")
                        .labelStyle(.iconOnly)
                } else {
                    Label("Find", systemImage: "magnifyingglass")
                        .labelStyle(.titleAndIcon)
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            .help("Find a node by name (⌘F)")

            audioToggleButton
            musicSuggestionButton

            Button {
                inspectorVisible.toggle()
            } label: {
                Image(systemName: inspectorVisible
                      ? "sidebar.right"
                      : "sidebar.squares.right")
            }
            .keyboardShortcut("i", modifiers: .command)
            .help(inspectorVisible ? "Hide info panel (⌘I)" : "Show info panel (⌘I)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)

        if occlusion.useFloatingCapsule {
            barRow
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
                )
                .padding(.leading, max(8, occlusion.leading))
                .padding(.trailing, max(8, occlusion.trailing))
                .padding(.top, max(8, occlusion.top))
        } else {
            barRow
                .padding(.top, occlusion.top)
                .background(.thinMaterial, ignoresSafeAreaEdges: [.top, .horizontal])
        }
    }

    /// Atlas-suggested music affordance. Appears as a subtle music
    /// note next to the speaker when the current atlas carries an
    /// author-curated suggestion AND the chime is on AND the user
    /// hasn't already accepted or declined for this atlas. Tap opens
    /// `MusicSuggestionPopover`.
    @ViewBuilder
    var musicSuggestionButton: some View {
        if MusicSuggestion.shouldOffer(for: store) {
            Button {
                showingMusicSuggestion = true
            } label: {
                Image(systemName: "music.note.list")
                    .foregroundStyle(Color.yellow.opacity(0.85))
                    .symbolEffect(.pulse)
            }
            .help("This atlas suggests music — tap to listen")
            .popover(isPresented: $showingMusicSuggestion,
                     arrowEdge: .top) {
                MusicSuggestionPopover(store: store,
                                       isPresented: $showingMusicSuggestion)
            }
        }
    }

    /// Audio identity control. Reflects the current atlas's chime
    /// preference; tapping flips it (and persists globally + to the
    /// atlas's on-disk config when writable). On enable, fires a
    /// confirmation chime so the change is *heard*, not just toggled.
    ///
    /// Uses `music.note` rather than a speaker glyph because what
    /// we're toggling is the atlas's *audio identity*, not a system
    /// volume control — speaker glyphs convention-suggest mute / volume
    /// and read as a system-tray control. The note reads as "this
    /// surface has sound" and matches the suggestion badge family.
    var audioToggleButton: some View {
        let enabled = store.config.audio.chimeEnabled
        return Button {
            store.setChimeEnabled(!enabled)
            if !enabled {
                // Just turned ON — confirm with the launch tone so
                // the user immediately hears what they enabled.
                ChimeSonifier.fireLaunchTone(enabled: true)
            }
        } label: {
            Image(systemName: "music.note")
                .foregroundStyle(enabled ? Color.yellow : Color.secondary)
                .opacity(enabled ? 1.0 : 0.55)
                .symbolRenderingMode(.hierarchical)
        }
        .help(enabled
              ? "Chime on selection enabled for this atlas — tap to mute"
              : "Chime on selection muted — tap to hear the atlas")
    }

    /// Zero-size keyboard-shortcut catchers for affordances we
    /// pulled out of the toolbar. SwiftUI binds `.keyboardShortcut`
    /// to the visible button — so when the buttons left, so did
    /// the shortcuts. These hidden buttons restore them.
    @ViewBuilder
    var hiddenShortcuts: some View {
        Group {
            // Both shortcuts open the unified Add Node sheet. ⌘N seeds
            // a connection to the current selection; ⌘⇧N opens unseeded
            // — useful when you want a standalone node from text capture.
            Button("") {
                guard store.canIngest else { return }
                composerSpawnWorld = nil
                composerSeedID = selectedNodeID
                activeSheet = .addNode
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("") {
                guard store.canIngest else { return }
                composerSpawnWorld = nil
                composerSeedID = nil
                activeSheet = .addNode
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
    }

    @ViewBuilder
    var atlasMenu: some View {
        Menu {
            Button {
                presentFolderPicker(.openAtlas)
            } label: {
                Label("Open Atlas Folder…", systemImage: "folder")
            }
            .keyboardShortcut("o", modifiers: .command)
            Button {
                activeSheet = .templatePicker
            } label: {
                Label("Create New Atlas…", systemImage: "folder.badge.plus")
            }
            Button {
                // Set the flag synchronously on both platforms. The
                // old `DispatchQueue.main.async` deferral on iOS —
                // originally a workaround for the "Menu button drops
                // the picker in the same runloop tick" bug — was
                // itself silently dropping the file importer on the
                // current SwiftUI version, so tapping "Import GEXF…"
                // launched nothing. This is the same fix already
                // applied to the folder picker (see
                // `presentFolderPicker`): a synchronous flag flip
                // from a Menu button is observed working.
                showingGEXFPicker = true
            } label: {
                Label("Import GEXF…", systemImage: "square.and.arrow.down.on.square")
            }
            if Self.recipeImportEnabled {
                Button {
                    activeSheet = .importRecipe
                } label: {
                    Label("Import from Recipe…", systemImage: "wand.and.stars")
                }
            }
            Divider()
            Button {
                activeSheet = .atlasSettings
            } label: {
                Label("Atlas Settings…", systemImage: "gearshape")
            }
            .disabled(!store.canIngest)

            Button {
                useMetalRenderer.toggle()
            } label: {
                Label(
                    useMetalRenderer ? "Renderer: Metal (High Speed)" : "Renderer: Canvas (Standard)",
                    systemImage: useMetalRenderer ? "bolt.fill" : "bolt.slash"
                )
            }

            Button {
                activeSheet = .about
            } label: {
                Label("About Terra Cognita…", systemImage: "info.circle")
            }

            if !store.library.entries.isEmpty {
                Divider()
                Text("Recent")
                ForEach(store.library.entries) { entry in
                    Button {
                        store.openLibraryEntry(entry.id)
                    } label: {
                        let suffix: String = {
                            if let n = entry.nodeCount, let e = entry.edgeCount {
                                return " — \(n) nodes / \(e) edges"
                            }
                            return ""
                        }()
                        Label(entry.displayName + suffix,
                              systemImage: "clock.arrow.circlepath")
                    }
                }
                Divider()
                Menu("Forget…") {
                    ForEach(store.library.entries) { entry in
                        Button("\(entry.displayName)", role: .destructive) {
                            store.forgetLibraryEntry(entry.id)
                        }
                    }
                }
            }

            Divider()
            Button(role: .destructive) {
                showingRestoreDemoConfirm = true
            } label: {
                Label("Restore Miyazaki Demo…", systemImage: "arrow.counterclockwise")
            }
        } label: {
            Label("Atlas", systemImage: "folder")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Open a markdown atlas folder (⌘O)")
        .confirmationDialog(
            "Restore Miyazaki Demo to its shipped state?",
            isPresented: $showingRestoreDemoConfirm,
            titleVisibility: .visible
        ) {
            Button("Restore Demo", role: .destructive) {
                store.resetToDefaultAtlas()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This discards any edits you've made to the Miyazaki demo atlas. Your other atlases are not affected.")
        }
    }

    /// Inspector body, factored out of `body` so SwiftUI's type
    /// inference doesn't have to chew through the whole graph view
    /// in one pass.
    @ViewBuilder
    var inspectorContent: some View {
        if let id = selectedNodeID {
            NodeInspectorView(
                nodeID: id,
                store: store,
                onSelectNode: { newID in selectedNodeID = newID },
                pendingIntent: $pendingInspectorIntent
            )
        } else {
            ContentUnavailableView(
                "No node selected",
                systemImage: "circle.dashed",
                description: Text("Tap a node in the graph to inspect it.")
            )
        }
    }

}
