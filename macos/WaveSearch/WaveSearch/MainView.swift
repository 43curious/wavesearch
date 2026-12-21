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
                announceAccessibility(store.lastBackendError ?? LocalizedText.count(search.results.count, .soundsLoaded))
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

            if modifiers == .command, event.keyCode == 40 { // ⌘K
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

            if modifiers == .shift, event.keyCode == 5 { // G
                store.selectLastResult()
                return nil
            }

            guard modifiers.isEmpty else { return event }

            switch event.keyCode {
            case 44: // /
                focusSearch()
                return nil
            case 53: // Esc
                focusSearch()
                return nil
            case 49: // Space
                PlayerController.shared.togglePlayPause()
                return nil
            case 36, 76: // Return / Enter
                store.playSelectedResult()
                return nil
            case 38, 125: // j / Down
                store.selectNextResult()
                return nil
            case 40, 126: // k / Up
                store.selectPreviousResult()
                return nil
            case 5: // g, gg → first result
                if let lastGPress, Date().timeIntervalSince(lastGPress) < 0.45 {
                    store.selectFirstResult()
                    self.lastGPress = nil
                } else {
                    lastGPress = Date()
                }
                return nil
            case 32: // u, alternative first result
                store.selectFirstResult()
                return nil
            case 4: // h
                PlayerController.shared.stepBackward()
                return nil
            case 37: // l
                PlayerController.shared.stepForward()
                return nil
            case 34: // i
                PlayerController.shared.markIn()
                return nil
            case 31: // o
                PlayerController.shared.markOut()
                return nil
            case 11: // b, reveal in Finder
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

/// Observes only scan/refinement progress, so frequent background updates
/// redraw this button and its popover rather than the whole header.
private struct IndexingStatusButton: View {
    let store: AppStore
    @ObservedObject var progress: IndexingProgress
    @ObservedObject var settings: SettingsState
    @State private var showsPopover = false

    var body: some View {
        if progress.isVisible {
            Button {
                showsPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    if progress.isIndexing {
                        InlineSpinner(size: 11, lineWidth: 1.5)
                    } else if settings.isRefinementPaused {
                        Image(systemName: "pause.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    } else if progress.hasRefinementBlocker {
                        Image(systemName: "clock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                    Text(progress.indexingPhase.isEmpty ? String(localized: "Indexing") : progress.indexingPhase)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AppTheme.panelRaised, in: Capsule())
                .overlay(Capsule().strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Indexing and refinement status")
            .accessibilityValue([progress.indexingPhase, progress.indexingProgress].filter { !$0.isEmpty }.joined(separator: ". "))
            .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
                IndexingProgressPopover(progress: progress, settings: settings)
                    .environmentObject(store)
            }
        }
    }
}

private struct IndexingProgressPopover: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var progress: IndexingProgress
    @ObservedObject var settings: SettingsState

    private var isScanning: Bool { store.isMetadataScanning }
    private var modeBinding: Binding<RefinementMode> {
        Binding(get: { settings.refinementMode }, set: { store.setRefinementMode($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                if progress.isIndexing {
                    InlineSpinner(size: 15, lineWidth: 2)
                } else if settings.isRefinementPaused {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.orange)
                } else if progress.hasRefinementBlocker {
                    Image(systemName: "clock.fill")
                        .foregroundStyle(.orange)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Text(progress.indexingPhase.isEmpty ? String(localized: "Indexing") : progress.indexingPhase)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isScanning {
                scanProgress
            } else {
                Picker("Refinement", selection: modeBinding) {
                    ForEach(RefinementMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(settings.refinementMode.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()
                queueRows
            }

            if let action {
                HStack {
                    Spacer()
                    action
                }
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private var scanProgress: some View {
        VStack(alignment: .leading, spacing: 6) {
            if progress.indexingExpectedCount > 0 {
                ProgressView(
                    value: min(Double(progress.indexingDiscoveredCount), Double(progress.indexingExpectedCount)),
                    total: Double(progress.indexingExpectedCount)
                )
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let started = progress.indexingStartedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(started))
                    HStack {
                        Text(LocalizedText.count(Int(progress.indexingDiscoveredCount), .filesDiscovered))
                        Spacer()
                        if progress.indexingExpectedCount > progress.indexingDiscoveredCount,
                           progress.indexingDiscoveredCount > 0, elapsed > 1 {
                            let remaining = elapsed * Double(progress.indexingExpectedCount - progress.indexingDiscoveredCount) / Double(progress.indexingDiscoveredCount)
                            Text("About \(compactDuration(remaining)) remaining")
                        }
                    }
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private var queueRows: some View {
        let snapshot = progress.refinementSnapshot
        let semanticStatus: String? = settings.refinementMode == .fastOnly
            ? String(localized: "Disabled by Fast only mode")
            : !progress.semanticAvailable
                ? snapshot.semanticConfigured
                    ? String(localized: "Local model will load when policy allows")
                    : String(localized: "Unavailable — install the optional CLAP model")
                : nil
        return Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            queueRow("Waveforms", ready: progress.waveformUniversalCount, pending: progress.waveformPendingCount,
                     skipped: 0, estimate: snapshot.estimate(for: .waveform))
            queueRow("Acoustic", ready: progress.acousticRefinedCount, pending: progress.acousticPendingCount,
                     skipped: progress.acousticFailedCount, estimate: snapshot.estimate(for: .acoustic))
            if let semanticStatus {
                GridRow {
                    Text("Semantic")
                    Text(semanticStatus)
                        .foregroundStyle(.secondary)
                        .gridCellColumns(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                queueRow("Semantic", ready: progress.semanticRefinedCount, pending: progress.semanticPendingCount,
                         skipped: progress.semanticFailedCount, estimate: snapshot.estimate(for: .semantic))
            }
        }
        .font(.system(size: 11))
    }

    /// One queue: ready of total, skipped only when some were, and a time estimate only while it runs.
    private func queueRow(_ title: LocalizedStringKey, ready: Int64, pending: Int64, skipped: Int64, estimate: String?) -> some View {
        GridRow {
            Text(title)
            ProgressView(value: Double(ready), total: Double(max(ready + pending + skipped, 1)))
                .controlSize(.small)
            VStack(alignment: .trailing, spacing: 1) {
                Text("\(ready.formatted()) of \((ready + pending + skipped).formatted())")
                    .monospacedDigit()
                if skipped > 0 {
                    Text("\(skipped.formatted()) skipped").foregroundStyle(.secondary)
                }
                if let estimate {
                    Text(estimate).foregroundStyle(.secondary)
                }
            }
            .gridColumnAlignment(.trailing)
        }
    }

    @ViewBuilder private var action: (some View)? {
        if isScanning {
            Button("Cancel") { store.cancelIndexing() }
                .controlSize(.small)
        } else if settings.isRefinementPaused {
            Button("Resume") { store.resumeBackgroundRefinement() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        } else if settings.refinementMode != .fastOnly {
            Button("Pause") { store.pauseBackgroundRefinement() }
                .controlSize(.small)
        }
    }
}

private func compactDuration(_ seconds: TimeInterval) -> String {
    LocalizedText.duration(seconds)
}

struct InlineSpinner: View {
    let size: CGFloat
    let lineWidth: CGFloat
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0.18, to: 0.88)
            .stroke(AppTheme.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
            .accessibilityHidden(true)
    }
}

private struct SearchWorkspaceView: View {
    let store: AppStore
    @ObservedObject var search: SearchState
    let resultsFocused: FocusState<Bool>.Binding

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                ResultsTableHeader()
                Divider()
                ResultsList(store: store, search: search, resultsFocused: resultsFocused)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Group {
                if let file = search.selectedFile {
                    Divider()
                    PlayerPanel(file: file, store: store)
                } else {
                    Divider()
                    PreviewPlaceholder()
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct ResultsTableHeader: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Duration")
                .frame(width: 64, alignment: .trailing)
            Text("Bitrate / Sample Rate")
                .frame(width: 126, alignment: .trailing)
                .help("Bit depth or encoded bitrate / sample rate in kHz")
            Text("Channels")
                .frame(width: 64, alignment: .trailing)
            Text("Library location")
                .frame(width: 170, alignment: .leading)
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.secondary)
        .textCase(.uppercase)
        .padding(.horizontal, 16)
        .frame(height: 28)
        .background(AppTheme.chrome)
    }
}

private struct ResultsList: View {
    let store: AppStore
    @ObservedObject var search: SearchState
    let resultsFocused: FocusState<Bool>.Binding
    @State private var selection: Int?

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: $selection) {
                ForEach(search.results) { file in
                    ResultRow(file: file, isSelected: search.selectedFile?.id == file.id,
                              location: search.libraryLocation(for: file), store: store)
                        .tag(file.id)
                        .id(file.id)
                        .listRowInsets(EdgeInsets())
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            store.selectFile(file, autoplay: true)
                        })
                        .onDrag { itemProviderForAudioImport(file) }
                }
                if search.canBrowseMore {
                    Button("Load More") { store.loadMore() }
                        .disabled(search.isSearching)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .focused(resultsFocused)
            .accessibilityLabel("Search results")
            .accessibilityIdentifier("sound-results")
            .overlay {
                if search.results.isEmpty {
                    ContentUnavailableView.search(text: search.query)
                        .allowsHitTesting(false)
                }
            }
            // Native List owns selection during rendering; publish changes after it.
            .onChange(of: selection) { _, id in
                guard let id, search.selectedFile?.id != id,
                      let file = search.results.first(where: { $0.id == id }) else { return }
                store.selectFile(file)
            }
            .onAppear { selection = search.selectedFile?.id }
            .onChange(of: search.selectedFile?.id) { _, id in
                selection = id
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

/// Observes favourites and its own metadata; the location is an input so
/// library renames redraw rows while file-count updates do not.
private struct ResultRow: View {
    let file: SoundFile
    let isSelected: Bool
    let location: String
    let store: AppStore
    @ObservedObject private var selects: SelectsState
    @ObservedObject private var metadataSignal: AudioMetadataSignal
    private let metadataStore = AudioMetadataStore.shared

    init(file: SoundFile, isSelected: Bool, location: String, store: AppStore) {
        self.file = file
        self.isSelected = isSelected
        self.location = location
        self.store = store
        _selects = ObservedObject(wrappedValue: store.selects)
        _metadataSignal = ObservedObject(wrappedValue: AudioMetadataStore.shared.signal(for: file.path))
    }

    private var metadata: AudioFileMetadata? {
        metadataStore.metadata(for: file)
    }

    private var accessibilitySummary: String {
        var parts = [file.durationMs > 0 ? LocalizedText.audioDuration(Double(file.durationMs) / 1000) : String(localized: "Duration unknown"),
                     location]
        if let channels = metadata?.channels { parts.append(LocalizedText.count(channels, .channels)) }
        if store.isFavourite(file) { parts.append(String(localized: "Favourite")) }
        if file.acousticGroupId != 0 { parts.append(String(localized: "Acoustic family")) }
        return parts.joined(separator: ", ")
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? AppTheme.accent : .secondary)
                    .frame(width: 20)

                Text(file.displayName)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if store.isFavourite(file) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.yellow)
                }

                if file.acousticGroupId != 0 {
                    Text("family")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(file.durationMs > 0 ? resultDurationString(file.durationMs) : "—")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)

            Text(metadata?.resolutionText ?? "…")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 126, alignment: .trailing)

            Text(metadata?.channelText ?? "…")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)

            Text(location)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 170, alignment: .leading)
                .help(file.path)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(isSelected ? AppTheme.accent.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .task(id: file) { await metadataStore.loadWhileVisible(file) }
    }

    var body: some View {
        rowContent
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(file.displayName)
            .accessibilityValue(accessibilitySummary)
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            .accessibilityAction { store.selectFile(file) }
            .accessibilityActions {
                Button("Play Preview") { store.selectFile(file, autoplay: true) }
                Button("Find Similar Sounds") { store.searchByExample(file) }
                Button(store.isFavourite(file) ? "Remove from Favourites" : "Add to Favourites") {
                    store.toggleFavourite(file)
                }
                Button("Reveal in Finder") { NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: "") }
            }
            // Here rather than on the list, so the favourite label follows `SelectsState`.
            .contextMenu {
                Button("Play Preview") { store.selectFile(file, autoplay: true) }
                Button("Find Similar Sounds") { store.searchByExample(file) }
                Button(store.isFavourite(file) ? "Remove from Favourites" : "Add to Favourites") {
                    store.toggleFavourite(file)
                }
                Button("Tags and Collections…") { store.selectFile(file); store.showsSelects = true }
                Button("Reveal in Finder") { NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: "") }
            }
    }
}

private func resultDurationString(_ durationMs: Int) -> String {
    let totalSeconds = max(durationMs, 0) / 1000
    let minutes = totalSeconds / 60
    let seconds = totalSeconds % 60
    return String(format: "%d:%02d", minutes, seconds)
}

private struct LibraryOverviewView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    OverviewCard(
                        title: String(localized: "Indexed Sounds"),
                        value: store.totalIndexedFiles.formatted(),
                        detail: String(localized: "Ready for instant prefix search"),
                        systemImage: "bolt.fill"
                    )
                    OverviewCard(
                        title: String(localized: "Libraries"),
                        value: store.folders.count.formatted(),
                        detail: String(localized: "Keep source drives mounted for smooth access"),
                        systemImage: "externaldrive.fill.badge.checkmark"
                    )
                }

                Text("Libraries")
                    .font(.system(size: 18, weight: .semibold))

                if store.folders.isEmpty {
                    ContentUnavailableView(
                        "Add your first library",
                        systemImage: "folder.badge.plus",
                        description: Text("Index a folder to start searching, previewing, and dragging clips into your editor.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .background(AppTheme.panelRaised, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(store.folders) { folder in
                            HStack(spacing: 14) {
                                Image(systemName: folder.isMissing ? "externaldrive.badge.xmark" : "folder.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(folder.isMissing ? .red : AppTheme.accent)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(folder.name)
                                        .font(.system(size: 14, weight: .semibold))
                                    Text(folder.path)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Text(folder.isMissing ? String(localized: "Missing") : LocalizedText.count(folder.fileCount, .files))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(folder.isMissing ? .red : .secondary)
                            }
                            .padding(16)
                            .background(AppTheme.panelRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct OverviewCard: View {
    let title: String
    let value: String
    let detail: String
    let systemImage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(AppTheme.accent)

            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            Text(value)
                .font(.system(size: 34, weight: .bold, design: .rounded))

            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(AppTheme.panelRaised, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
        )
    }
}

private struct PreviewPlaceholder: View {
    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text("Pick a sound")
                .font(.system(size: 18, weight: .semibold))
            Text("Preview, set in and out points, then drag the clip into DaVinci or any other timeline.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 240)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .frame(height: 250)
        .background(AppTheme.panelSunken)
    }
}
