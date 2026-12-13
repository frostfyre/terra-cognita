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
        }
        .defaultSize(width: 1280, height: 820)
    }
}
