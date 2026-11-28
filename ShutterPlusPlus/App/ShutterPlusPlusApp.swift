import SwiftUI

@main
struct ShutterPlusPlusApp: App {
    @StateObject private var store = CameraStore()

    var body: some Scene {
        WindowGroup {
            ContentView(store: store)
                .tint(.orange)
        }
    }
}
