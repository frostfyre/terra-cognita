import SwiftUI
import AppKit
import TerraCognitaKit

@main
struct TerraCognitaMacApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        // The app menu's title comes from CFBundleName, which the build
        // derives from PRODUCT_NAME ("Terra Cognita Atlas") — no runtime
        // renaming needed (and none would work from init(): the main
        // menu doesn't exist yet at this point).
    }

    var body: some Scene {
        WindowGroup("Terra Cognita Atlas") {
            GraphView()
                .onAppear(perform: enterFullScreenOnFirstLaunch)
        }
        .commands {
            // Discoverable entry point for the one In-App Purchase —
            // App Review 2.1(b) couldn't locate the paywall behind the
            // toolbar's PRO badge alone. Lands right under "About".
            CommandGroup(after: .appInfo) {
                Button("Terra Cognita Pro…") {
                    NotificationCenter.default.post(name: .terraCognitaShowPaywall,
                                                    object: nil)
                }
            }
        }
    }

    /// One-shot fullscreen toggle on the first window after launch.
    /// Deferred to the next runloop so the NSWindow exists; guarded
    /// against re-entry if the user manually exits fullscreen and
    /// the view re-appears (e.g. after a sheet dismissal).
    private func enterFullScreenOnFirstLaunch() {
        guard !Self.hasEnteredFullScreen else { return }
        Self.hasEnteredFullScreen = true
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: { $0.title == "Terra Cognita Atlas" })
                            ?? NSApp.windows.first,
                  !window.styleMask.contains(.fullScreen) else { return }
            window.toggleFullScreen(nil)
        }
    }

    private static var hasEnteredFullScreen = false
}
