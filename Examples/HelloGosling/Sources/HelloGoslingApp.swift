import SwiftUI
import Gosling

/// The dogfood app: one screen, one job. Scan for straps, connect, watch
/// the hello, trigger a real historical sync and watch the data arrive.
/// If anything here misbehaves, the harness has a bug.
@main
struct HelloGoslingApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
