import SwiftUI
import WaveSearchKit

@main
struct WaveSearchApp: App {
    @StateObject private var store = AppStore()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycle

    var body: some Scene {
        Window("WaveSearch", id: "main") {
            ContentView()
                .environmentObject(store)
                .appAppearance()
                .frame(minWidth: 900, minHeight: 600)
                .onAppear { lifecycle.store = store }
                .modifier(SearchShortcutActivation())
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            WaveSearchCommands(store: store, search: store.search)
        }

        Settings {
            AppSettingsView()
                .environmentObject(store)
                .appAppearance()
        }

        Window("Keyboard Shortcuts", id: "shortcuts") {
            KeyboardShortcutsView().appAppearance()
        }
        .windowResizability(.contentSize)
    }
}
