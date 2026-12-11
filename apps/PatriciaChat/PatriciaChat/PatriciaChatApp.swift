import SwiftUI

@main
struct PatriciaChatApp: App {
    @State private var store = ChatStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(store)
        }
        #if os(macOS)
        .defaultSize(width: 520, height: 720)
        #endif
    }
}
