import SwiftUI
import AppKit

/// Observes only `SearchState`; library, sidebar and lifecycle changes on
/// `AppStore` do not re-evaluate the search workspace, results or player.
struct MainView: View {
    let store: AppStore
    @ObservedObject var search: SearchState
    @State private var query: String = ""
    @FocusState private var searchFocused: Bool
    @State private var keyMonitor: Any?
    @FocusState private var resultsFocused: Bool
    @Environment(\.openWindow) private var openWindow
    @State private var lastGPress: Date?

    var body: some View {
        VStack(spacing: 0) {
            SearchHeader(search: search, query: $query, searchFocused: $searchFocused)

            Divider()

            // Show overview only when "All Libraries" is selected and no search query.
            // When a specific library is selected (even with empty query), show its sounds.
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && search.selectedFolderId == nil && !search.isExampleSearch && search.selectsFilter == nil {
                LibraryOverviewView()
            } else {
                SearchWorkspaceView(store: store, search: search, resultsFocused: $resultsFocused)
            }
        }
        .background(SelectsSheetPresenter(store: store, selects: store.selects))
        .background(ExportSheetPresenter())
        .background(MetadataSheetPresenter(store: store))
        .background(RefinementPauseAnnouncer(settings: store.settings))
        .background(ScanAnnouncer(store: store))
        .background(AppTheme.panel)
        .animation(.spring(response: 0.26, dampingFraction: 0.92), value: search.selectedFile?.id)
        .animation(.easeOut(duration: 0.16), value: search.results.count)
        .onAppear {
            query = search.query
            searchFocused = true
            installKeyboardMonitor()
            if search.selectedFolderId != nil, search.query.isEmpty,
               !search.isExampleSearch, search.selectsFilter == nil {
                store.search("")
            }
        }
        .onDisappear {
            removeKeyboardMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: GlobalSearchShortcut.focusNotification)) { _ in
            focusSearch()
        }
        .onChange(of: query) { _, newValue in
            if newValue != search.query { store.search(newValue) }
        }
        .onChange(of: search.query) { _, newValue in
            if newValue != query {
                query = newValue
            }
        }
        .onChange(of: search.isSearching) { wasSearching, isSearching in
            if wasSearching, !isSearching, store.canUseLibrary {
                announceAccessibility(store.lastBackendError ?? LocalizedText.count(search.total, .sounds))
            }
        }
    }

    private func installKeyboardMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window?.identifier?.rawValue == "main",
                  event.window?.attachedSheet == nil, NSApp.modalWindow == nil,
                  store.canUseLibrary else { return event }
            // Arrow keys can carry function/numeric-pad flags; Caps Lock also
            // must not disable the normal preview/navigation commands.
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased()

            if modifiers == .command, key == "k" { // ⌘K
                focusSearch()
                return nil
            }

            if searchFocused || isTextInputFocused() {
                if event.keyCode == 53, modifiers.isEmpty { // Esc
                    searchFocused = false
                    resultsFocused = true
                    return nil
                }
                return event
            }

            if event.characters == "?", modifiers.isEmpty || modifiers == .shift {
                openWindow(id: "shortcuts")
                return nil
            }

            // Bare preview keys belong to results. Native sidebar, slider, button,
            // picker and menu focus keeps its normal keyboard behavior.
            guard resultsFocused else { return event }

            // Match `/` by character so Shift+7 works on Spanish ISO and other layouts.
            if event.characters == "/", modifiers.isEmpty || modifiers == .shift {
                focusSearch()
                return nil
            }

            if modifiers == .shift, key == "g" { // G
                store.selectLastResult()
                return nil
            }

            guard modifiers.isEmpty else { return event }

            switch event.keyCode {
            case 53: // Esc
                focusSearch()
                return nil
            case 49: // Space
                PlayerController.shared.togglePlayPause()
                return nil
            case 36, 76: // Return / Enter
                store.playSelectedResult()
                return nil
            case 125: // Down
                store.selectNextResult()
                return nil
            case 126: // Up
                store.selectPreviousResult()
                return nil
            default:
                break
            }

            switch key {
            case "j":
                store.selectNextResult()
                return nil
            case "k":
                store.selectPreviousResult()
                return nil
            case "g": // g, gg → first result
                if let lastGPress, Date().timeIntervalSince(lastGPress) < 0.45 {
                    store.selectFirstResult()
                    self.lastGPress = nil
                } else {
                    lastGPress = Date()
                }
                return nil
            case "u": // alternative first result
                store.selectFirstResult()
                return nil
            case "h":
                PlayerController.shared.stepBackward()
                return nil
            case "l":
                PlayerController.shared.stepForward()
                return nil
            case "i":
                PlayerController.shared.markIn()
                return nil
            case "o":
                PlayerController.shared.markOut()
                return nil
            case "b": // reveal in Finder
                store.revealSelectedResult()
                return nil
            default:
                return event
            }
        }
    }

    private func focusSearch() {
        searchFocused = true
    }

    private func removeKeyboardMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func isTextInputFocused() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }
}

private struct SearchHeader: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var search: SearchState
    @Binding var query: String
    let searchFocused: FocusState<Bool>.Binding
    @State private var isAudioDropTargeted = false

    private var placeholder: String {
        if let filter = search.selectsFilter { return filter.title + String(localized: " · type to search normally") }
        if search.isExampleSearch { return String(localized: "Similar to \(search.exampleSourceName)") }
        if let id = search.selectedFolderId,
           let folder = store.folders.first(where: { $0.id == id }) {
            return String(localized: "Filter \(folder.name)…")
        }
        return String(localized: "Search all libraries…")
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                TextField(placeholder, text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .focused(searchFocused)
                    .accessibilityLabel("Search sounds")
                    .accessibilityHint("Search filenames and metadata, or enter a duration filter")

                if search.isSearching {
                    InlineSpinner(size: 12, lineWidth: 1.5)
                }

                if !query.isEmpty || search.isExampleSearch || search.selectsFilter != nil {
                    Button {
                        query = ""
                        store.search("")
                        searchFocused.wrappedValue = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search and cancel pending matches")
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: 560)
            .background(AppTheme.panelSunken, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(AppTheme.hairline, lineWidth: 1)
            )

            UCSCategoryMenu(store: store, settings: store.settings)
                .disabled(!store.canUseLibrary)
                .help("Filter by a recognized UCS category; combine with text or duration")
                .task(id: search.selectedFolderId) { await store.refreshCategories() }

            SearchMemoryMenu(store: store, search: search, memory: store.searches)
                .disabled(!store.canUseLibrary)

            Button {
                store.chooseSearchExample()
            } label: {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help("Choose an audio file, or drop one onto this search bar, to find similar sounds")
            .accessibilityLabel("Find Similar Sounds")
            .disabled(!store.canUseLibrary)

            Spacer()

            IndexingStatusButton(store: store, progress: store.progress, settings: store.settings)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(AppTheme.chrome)
        .overlay {
            if isAudioDropTargeted {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(AppTheme.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            store.acceptSearchExamples(urls)
        } isTargeted: { isAudioDropTargeted = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let error = store.lastBackendError {
                Text(error)
                    .foregroundStyle(.red)
                    .font(.system(size: 11))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .background(AppTheme.chrome)
            } else if search.isExampleSearch {
                Text(search.isSearching
                    ? String(localized: "Analyzing \(search.exampleSourceName) and finding matches…")
                    : String(localized: "Similar to \(search.exampleSourceName) · \(LocalizedText.count(search.results.count, .matches))"))
                    .foregroundStyle(.secondary)
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .background(AppTheme.chrome)
            }
        }
    }
}

private struct SelectsSheetPresenter: View {
    let store: AppStore
    @ObservedObject var selects: SelectsState

    var body: some View {
        Color.clear
            .sheet(isPresented: $selects.showsSelects) {
                SelectsView(selects: selects, search: store.search).environmentObject(store)
            }
    }
}

private struct ExportSheetPresenter: View {
    @ObservedObject private var exporter = AudioExporter.shared

    var body: some View {
        Color.clear
            .sheet(isPresented: Binding(get: { !exporter.choosing.isEmpty }, set: { if !$0 { exporter.choosing = [] } })) {
                ExportView(files: exporter.choosing)
            }
            .onChange(of: exporter.isExporting) { _, _ in announceAccessibility(exporter.status) }
    }
}

private struct MetadataSheetPresenter: View {
    let store: AppStore
    @ObservedObject private var editor = MetadataEditor.shared

    var body: some View {
        Color.clear
            .sheet(isPresented: Binding(get: { !editor.editing.isEmpty }, set: { if !$0 { editor.editing = [] } })) {
                MetadataView(store: store, files: editor.editing)
            }
            .alert("Edit Metadata", isPresented: Binding(get: { editor.failure != nil }, set: { if !$0 { editor.failure = nil } })) {
                Button("OK") {}
            } message: { Text(verbatim: editor.failure ?? "") }
    }
}

/// Announces scan start and finish from a leaf, so `MainView` need not observe `AppStore`.
private struct ScanAnnouncer: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Color.clear
            .onChange(of: store.isMetadataScanning) { _, _ in
                if !store.progress.indexingPhase.isEmpty { announceAccessibility(store.progress.indexingPhase) }
            }
    }
}

private struct RefinementPauseAnnouncer: View {
    @ObservedObject var settings: SettingsState

    var body: some View {
        Color.clear
            .onChange(of: settings.isRefinementPaused) { _, paused in
                announceAccessibility(paused ? String(localized: "Background refinement paused") : String(localized: "Background refinement resumed"))
            }
    }
}

private struct UCSCategoryMenu: View {
    let store: AppStore
    @ObservedObject var settings: SettingsState

    var body: some View {
        Menu {
            if settings.categoryFacets.isEmpty {
                Text("No recognized UCS categories. Re-index to refresh metadata.")
            }
            ForEach(CategoryFacet.groups(settings.categoryFacets), id: \.name) { group in
                Menu(group.name) {
                    ForEach(group.facets) { facet in
                        Button("\(facet.subcategory) · \(facet.count)") { store.searchCategory(facet.id) }
                    }
                }
            }
        } label: {
            Label("UCS Categories", systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}
