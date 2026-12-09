import SwiftUI

@main
struct DesktopApp: App {
    var body: some Scene {
        WindowGroup("AI Board", id: "board") {
            BoardView()
        }
        .defaultSize(width: 1060, height: 680)
        .windowResizability(.contentMinSize)
    }
}
