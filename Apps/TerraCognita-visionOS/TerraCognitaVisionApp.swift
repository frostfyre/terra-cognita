import SwiftUI
import TerraCognitaKit

@main
struct TerraCognitaVisionApp: App {
    var body: some Scene {
        WindowGroup("Terra Cognita Atlas") {
            GraphView()
        }
        .defaultSize(width: 1280, height: 820)
    }
}
