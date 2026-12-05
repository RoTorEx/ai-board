import SwiftUI

@main
struct DesktopApp: App {
    var body: some Scene {
        WindowGroup("AI Board", id: "board") {
            BoardView()
        }
        .defaultSize(width: 935, height: 550)
        .windowResizability(.contentMinSize)
    }
}
