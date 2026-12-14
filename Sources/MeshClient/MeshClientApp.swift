import SwiftUI
import MeshClientCore

@main
struct MeshClientApp: App {
    @StateObject private var session = MeshSession()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(session)
                .frame(minWidth: 760, minHeight: 480)
                .onAppear { session.start() }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}