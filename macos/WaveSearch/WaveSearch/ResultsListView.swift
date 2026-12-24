import SwiftUI
import AppKit

struct SearchWorkspaceView: View {
    let store: AppStore
    @ObservedObject var search: SearchState
    let resultsFocused: FocusState<Bool>.Binding

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                ResultsTableHeader(store: store, search: search)
                Divider()
                ResultsList(store: store, search: search, resultsFocused: resultsFocused)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Group {
                if let file = search.selectedFile {
                    Divider()
                    PlayerPanel(file: file, store: store, selectionCount: search.selectedIDs.count)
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
    let store: AppStore
    @ObservedObject var search: SearchState

    private var summary: String {
        if search.isApproximate, !search.isExampleSearch { return String(localized: "Closest matches: \(search.total.formatted())") }
        let total = LocalizedText.count(search.total, .sounds)
        guard search.selectedIDs.count > 1 else { return total }
        return String(localized: "\(search.selectedIDs.count.formatted()) of \(total) selected")
    }

    private func title(_ name: LocalizedStringKey, _ sort: ResultSort) -> some View {
        let isSorted = search.order.sort == sort && !search.isExampleSearch
        return Button { store.sortResults(by: sort) } label: {
            HStack(spacing: 3) {
                Text(name).lineLimit(1)
                if isSorted { Image(systemName: search.order.descending ? "chevron.down" : "chevron.up").font(.system(size: 8, weight: .bold)) }
            }
            .foregroundStyle(isSorted ? AnyShapeStyle(AppTheme.accent) : AnyShapeStyle(.secondary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(search.isExampleSearch)
        .accessibilityValue(isSorted ? (search.order.descending ? Text("Descending") : Text("Ascending")) : Text(verbatim: ""))
        .accessibilityHint("Sorts the results")
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                title("Name", .name)
                Text(summary).textCase(nil).lineLimit(1).monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            title("Duration", .duration)
                .frame(width: 64, alignment: .trailing)
            title("Bitrate / Sample Rate", .sampleRate)
                .frame(width: 126, alignment: .trailing)
                .help("Bit depth or encoded bitrate / sample rate in kHz")
            Text("Channels")
                .frame(width: 64, alignment: .trailing)
            title("Modified", .date)
                .frame(width: 72, alignment: .trailing)
            Text("Library location")
                .frame(minWidth: 90, maxWidth: 170, alignment: .leading)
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
    @State private var selection: Set<Int> = []

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: $selection) {
                ForEach(search.results) { file in
                    ResultRow(file: file, isSelected: search.selectedIDs.contains(file.id),
                              selectionCount: search.selectedIDs.contains(file.id) ? search.selectedIDs.count : 1,
                              location: search.libraryLocation(for: file), store: store)
                        .tag(file.id)
                        .id(file.id)
                        .listRowInsets(EdgeInsets())
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            store.selectFile(file, autoplay: true)
                        })
                        // Unlike onDrag, this drags every selected row.
                        .itemProvider { itemProviderForAudioImport(file) }
                }
                if search.canBrowseMore {
                    Button("Load More") { store.loadMore() }
                        .disabled(search.isSearching)
                        .onAppear { store.loadMore() } // Scrolled to the end.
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
            .onChange(of: selection) { _, ids in
                if ids.isEmpty { selection = search.selectedIDs } else { store.selectRows(ids) }
            }
            .onAppear { selection = search.selectedIDs }
            .onChange(of: search.selectedIDs) { _, ids in selection = ids }
            .onChange(of: search.selectedFile?.id) { _, id in
                if let id, search.selectedIDs.count < 2 { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

/// Observes favourites and its own metadata; the location is an input so
/// library renames redraw rows while file-count updates do not.
private struct ResultRow: View {
    let file: SoundFile
    let isSelected: Bool
    let selectionCount: Int
    let location: String
    let store: AppStore
    @ObservedObject private var selects: SelectsState
    @ObservedObject private var metadataSignal: AudioMetadataSignal
    private let metadataStore = AudioMetadataStore.shared

    init(file: SoundFile, isSelected: Bool, selectionCount: Int, location: String, store: AppStore) {
        self.file = file
        self.isSelected = isSelected
        self.selectionCount = selectionCount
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
                RowIcon(systemName: "waveform.path.ecg.rectangle", color: isSelected ? AppTheme.accent : .secondary)
                    .font(.system(size: 14, weight: .medium))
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

            Text(metadataStore.modified(file)?.formatted(date: .numeric, time: .omitted) ?? "…")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(location)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 90, maxWidth: 170, alignment: .leading)
                .help(file.path)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(isSelected ? AppTheme.accent.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .task(id: file) { await metadataStore.loadWhileVisible(file) }
    }

    @ViewBuilder
    private var rowActions: some View {
        if selectionCount == 1 {
            Button("Play Preview") { store.selectFile(file, autoplay: true) }
            Button("Find Similar Sounds") { store.searchByExample(file) }
        } else {
            Text(LocalizedText.count(selectionCount, .sounds))
        }
        Button(store.search.targets(of: file).allSatisfy(store.isFavourite) ? "Remove from Favourites" : "Add to Favourites") {
            store.toggleFavourites(store.search.targets(of: file))
        }
        Button("Tags and Collections…") {
            if !store.search.selectedIDs.contains(file.id) { store.selectFile(file) }
            store.showsSelects = true
        }
        Button("Edit Metadata…") { MetadataEditor.shared.editing = store.search.targets(of: file) }
        Button("Export…") { AudioExporter.shared.choosing = store.search.targets(of: file) }
        ForEach(TimelineEditor.installed) { editor in
            Button("Insert in \(editor.name)") {
                TimelineInserter.shared.insert(store.search.targets(of: file), range: nil, duration: 0, in: editor)
            }
        }
        Button("Reveal in Finder") { store.reveal(store.search.targets(of: file)) }
    }

    var body: some View {
        rowContent
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(file.displayName)
            .accessibilityValue(accessibilitySummary)
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            .accessibilityAction { store.selectFile(file) }
            .accessibilityActions { rowActions }
            // Here rather than on the list, so the favourite label follows `SelectsState`.
            .contextMenu { rowActions }
    }
}

private func resultDurationString(_ durationMs: Int) -> String {
    let totalSeconds = max(durationMs, 0) / 1000
    let minutes = totalSeconds / 60
    let seconds = totalSeconds % 60
    return String(format: "%d:%02d", minutes, seconds)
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
