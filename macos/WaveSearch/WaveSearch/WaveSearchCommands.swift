import SwiftUI
import WaveSearchKit

struct WaveSearchCommands: Commands {
    @ObservedObject var store: AppStore
    @ObservedObject var search: SearchState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        // The Settings scene supplies the standard Settings command.
        CommandGroup(replacing: .sidebar) {
            Button(store.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                store.isSidebarVisible.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
        }
        CommandMenu("Library") {
            Button("Tags, Collections & Favourites…") { store.showsSelects = true }
                .disabled(!store.canUseLibrary)
            Button("Browse Favourites") { store.browseSelects(kind: UInt32(WS_SELECTS_FAVOURITE)) }
                .disabled(!store.canUseLibrary)
            Button("Edit Metadata…") { MetadataEditor.shared.editing = search.selectedFiles }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(!store.canModifyLibraries || search.selectedFile == nil)
            Button("Export…") { AudioExporter.shared.choosing = search.selectedFiles }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!store.canUseLibrary || search.selectedFile == nil)
            Divider()
            Button("Add Library…") { store.addFolder() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(!store.canModifyLibraries)
            if let folder = store.folders.first(where: { $0.id == search.selectedFolderId }) {
                Menu(folder.name) {
                    LibraryFolderActions(folder: folder).environmentObject(store)
                }
            }
        }
        CommandGroup(after: .help) {
            Button("Keyboard Shortcuts…") { openWindow(id: "shortcuts") }
                .keyboardShortcut("?", modifiers: .command)
        }
    }
}

struct KeyboardShortcutsView: View {
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard Shortcuts").font(.title2.bold())
            Text("Preview keys work while results have focus. Press Esc in search to focus results; press Esc again or ⌘K to return to search. Tab and Shift–Tab move between controls; arrows adjust the focused control.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 32, verticalSpacing: 9) {
                shortcut(String(localized: "⌘K or /"), String(localized: "Focus search"))
                shortcut(String(localized: "↓ / ↑ or j / k"), String(localized: "Next / previous sound"))
                shortcut(String(localized: "gg or u / Shift–G"), String(localized: "First / last sound"))
                shortcut(String(localized: "Return"), String(localized: "Play from the in point"))
                shortcut(String(localized: "Space"), String(localized: "Play / pause"))
                shortcut("h / l", String(localized: "Shuttle backward / forward; repeat to accelerate"))
                shortcut("i / o", String(localized: "Set in / out point at the playhead"))
                shortcut("b", String(localized: "Reveal selected sound in Finder"))
                shortcut("⌘⇧C", String(localized: "Copy sound or range for your editor"))
                shortcut("⌘I", String(localized: "Edit the metadata inside WAV files"))
                shortcut("⌘E", String(localized: "Export what you hear"))
                shortcut("⌘⇧T", String(localized: "Insert at the playhead of DaVinci Resolve or REAPER"))
                shortcut("⌃⌘S", String(localized: "Show / hide sidebar"))
                shortcut("⌘⇧O", String(localized: "Add a library"))
                shortcut("⌘,", String(localized: "Open Settings"))
                shortcut(String(localized: "? or ⌘?"), String(localized: "Show keyboard shortcuts"))
            }
            Text("Click the waveform to seek and drag across it to select a range, or press I and O to mark one. Copy for Editor follows your import preference: keep the full original file in place, or copy to Exports and trim selected ranges. Paste into an editor that accepts file URLs.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Close") { dismissWindow(id: "shortcuts") }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func shortcut(_ keys: String, _ action: String) -> some View {
        GridRow {
            Text(keys).monospaced().fixedSize()
            Text(action).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
