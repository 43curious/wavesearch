import SwiftUI
import WaveSearchKit

// Swift String equality folds canonical Unicode equivalents; catalog names are
// byte-exact. Keep their distinct menu/row identities without changing spelling.
private struct SelectsName: Identifiable {
    let name: String
    var id: Data { Data(name.utf8) }
    static func unique(_ names: [String]) -> [SelectsName] {
        var seen: Set<Data> = []
        return names.map { SelectsName(name: $0) }.filter { seen.insert($0.id).inserted }.sorted { $0.id.lexicographicallyPrecedes($1.id) }
    }
}

struct SelectsView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var selects: SelectsState
    @ObservedObject var search: SearchState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var player = PlayerController.shared
    @State private var tag = ""
    @State private var collection = ""
    @State private var savesRange = false
    @State private var referenceToRemove: SelectsSource?
    @State private var renameTarget: SelectsFilter?
    @State private var renamedName = ""
    @FocusState private var renameFocused: Bool

    private var tags: [SelectsName] { SelectsName.unique(selects.document.sources.flatMap(\.tags)) }
    private var collections: [SelectsName] { SelectsName.unique(selects.document.sources.flatMap { $0.collections.map(\.name) }) }
    private var canEdit: Bool { store.canUseLibrary && !selects.isEditing }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Tags, Collections & Favourites").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Saved in your catalog. JSON export includes missing references and ranges; audio files stay in place.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Import JSON…") { store.importSelects() }
                Button("Export JSON…") { store.exportSelects() }
                Menu("Browse") {
                    Button("Favourites") { browse(UInt32(WS_SELECTS_FAVOURITE), "") }
                    Section("Tags") {
                        ForEach(tags) { entry in Button(entry.name) { browse(UInt32(WS_SELECTS_TAG), entry.name) } }
                    }
                    Section("Collections") {
                        ForEach(collections) { entry in Button(entry.name) { browse(UInt32(WS_SELECTS_COLLECTION), entry.name) } }
                    }
                }
                Menu("Rename") {
                    Section("Tags") {
                        ForEach(tags) { entry in
                            Button(entry.name) { beginRename(UInt32(WS_SELECTS_TAG), entry.name) }
                        }
                    }
                    Section("Collections") {
                        ForEach(collections) { entry in
                            Button(entry.name) { beginRename(UInt32(WS_SELECTS_COLLECTION), entry.name) }
                        }
                    }
                }
                .disabled(tags.isEmpty && collections.isEmpty)
                Spacer()
                if selects.isEditing { ProgressView().controlSize(.small) }
            }
            .disabled(!canEdit)

            if let file = search.selectedFile {
                let files = search.selectedFiles
                GroupBox(files.count > 1 ? "Selected: \(LocalizedText.count(files.count, .sounds))" : "Selected: \(file.name)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            TextField("Tag", text: $tag).accessibilityLabel("New tag")
                            Group {
                                Button("Add Tag") { store.editSelects(files: files, kind: UInt32(WS_SELECTS_TAG), name: tag) }
                                if files.count > 1 {
                                    Button("Remove Tag") { store.editSelects(files: files, kind: UInt32(WS_SELECTS_TAG), name: tag, enabled: false) }
                                }
                            }
                            .disabled(tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        HStack {
                            TextField("Collection", text: $collection).accessibilityLabel("Collection name")
                            Toggle("Selected range", isOn: $savesRange)
                                .disabled(files.count > 1 || player.currentFile?.id != file.id || player.selection == nil || player.duration <= 0)
                            Button("Add to Collection") { addCollection(files) }
                                .disabled(collection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (usesRange && savedRange == nil))
                        }
                    }
                    .padding(6)
                }
                .disabled(!canEdit)
            }

            List(selects.document.sources) { source in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: source.favourite ? "star.fill" : "waveform")
                            .foregroundStyle(source.favourite ? Color.orange : Color.secondary)
                        Text(URL(fileURLWithPath: source.path).lastPathComponent).fontWeight(.medium)
                        Spacer()
                        if source.file_id == nil {
                            Text("Unresolved").foregroundStyle(.secondary)
                            if let selected = search.selectedFile {
                                Button("Link to Selected Sound") { store.relinkSelects(source, to: selected) }
                                    .help("Use the selected sound for this reference and merge its annotations")
                            }
                        }
                        Button("Remove Saved Reference…", role: .destructive) { referenceToRemove = source }
                    }
                    Text(source.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    ForEach(source.tags.map { SelectsName(name: $0) }) { entry in
                        HStack {
                            Label(entry.name, systemImage: "tag")
                            Spacer()
                            if let file = selected(source) {
                                Button("Remove Tag") { store.editSelects(file: file, kind: UInt32(WS_SELECTS_TAG), name: entry.name, enabled: false) }
                            }
                        }
                    }
                    ForEach(source.collections, id: \.identity) { member in
                        HStack {
                            Label(member.name, systemImage: "folder")
                            if let start = member.start_ms, let end = member.end_ms {
                                Text(String(format: "%.3f–%.3f s", locale: Locale.current, Double(start) / 1000, Double(end) / 1000)).monospacedDigit()
                                if let file = selected(source) {
                                    if canPreview(file), member.previewRange(duration: player.duration) == nil {
                                        Text("Range is outside this audio file").foregroundStyle(.secondary)
                                    } else {
                                        Button("Use Range") { applyRange(member, file: file) }
                                            .disabled(!canPreview(file))
                                    }
                                }
                            }
                            Spacer()
                            if let file = selected(source) {
                                Button("Remove from Collection") { store.editSelects(file: file, kind: UInt32(WS_SELECTS_COLLECTION), name: member.name, range: member, enabled: false) }
                            }
                        }
                    }
                }
                .padding(.vertical, 5)
                .disabled(!canEdit)
            }
            Text("Browse a tag or collection to select its sounds. To edit a saved entry or use its range, select that sound in the results first. Unresolved entries can be linked to the selected indexed sound.")
                .font(.caption).foregroundStyle(.secondary)
            if let status = selects.status { Text(status).font(.callout).textSelection(.enabled) }
        }
        .padding(20)
        .frame(minWidth: 760, idealWidth: 840, minHeight: 540)
        .task { await store.refreshSelects() }
        .sheet(isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            if let target = renameTarget {
                VStack(alignment: .leading, spacing: 12) {
                    Text(renameTitle).font(.headline)
                    Text("Rename \(target.name) across all saved references. If the new name exists, entries are combined and all saved ranges are retained.")
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("New name", text: $renamedName).focused($renameFocused)
                    HStack {
                        Spacer()
                        Button("Cancel") { renameTarget = nil }.keyboardShortcut(.cancelAction)
                        Button("Rename") {
                            store.renameSelects(kind: target.kind, from: target.name, to: renamedName)
                            renameTarget = nil
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canEdit || renamedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || renamedName.utf8.elementsEqual(target.name.utf8))
                    }
                }
                .padding(20)
                .frame(width: 480)
                .onAppear { renameFocused = true }
            }
        }
        .alert("Remove Saved Reference?", isPresented: Binding(
            get: { referenceToRemove != nil },
            set: { if !$0 { referenceToRemove = nil } }
        ), presenting: referenceToRemove) { source in
            Button("Remove Saved Reference", role: .destructive) { store.removeSelectsReference(source) }
            Button("Cancel", role: .cancel) {}
        } message: { source in
            Text("Remove all tags, collection ranges and favourite status for \(URL(fileURLWithPath: source.path).lastPathComponent)? The indexed sound and audio file stay in place. Importing an older JSON export can restore these annotations.")
        }
    }

    private var renameTitle: String {
        renameTarget?.kind == UInt32(WS_SELECTS_TAG) ? String(localized: "Rename Tag") : String(localized: "Rename Collection")
    }

    private func beginRename(_ kind: UInt32, _ name: String) {
        renamedName = name
        renameTarget = SelectsFilter(kind: kind, name: name)
    }

    private func selected(_ source: SelectsSource) -> SoundFile? {
        guard let file = search.selectedFile, Int32(file.id) == source.file_id else { return nil }
        return file
    }

    private var savedRange: SelectsMembership? {
        guard let file = search.selectedFile, player.currentFile?.id == file.id,
              let range = player.selection, player.duration > 0 else { return nil }
        let start = (range.lowerBound * player.duration * 1000).rounded(.down)
        let end = (range.upperBound * player.duration * 1000).rounded(.up)
        guard start >= 0, end > start, end <= Double(Int32.max) else { return nil }
        return SelectsMembership(name: collection, start_ms: Int64(start), end_ms: Int64(end))
    }

    /// A range belongs to one sound.
    private var usesRange: Bool { savesRange && search.selectedIDs.count < 2 }

    private func addCollection(_ files: [SoundFile]) {
        store.editSelects(files: files, kind: UInt32(WS_SELECTS_COLLECTION), name: collection, range: usesRange ? savedRange : nil)
    }

    private func canPreview(_ file: SoundFile) -> Bool {
        player.currentFile?.id == file.id && !player.isPreparing && player.duration > 0
    }

    private func applyRange(_ member: SelectsMembership, file: SoundFile) {
        guard canPreview(file), let range = member.previewRange(duration: player.duration) else { return }
        player.setSelection(range)
    }

    private func browse(_ kind: UInt32, _ name: String) {
        store.browseSelects(kind: kind, name: name)
        dismiss()
    }
}
