import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers
import WaveSearchKit

/// Portable selects, tags, collections, and favourites state, published
/// separately from `AppStore` so edits do not invalidate unrelated views.
@MainActor
final class SelectsState: ObservableObject {
    @Published var showsSelects = false
    @Published var document = SelectsDocument()
    @Published var isEditing = false
    @Published var status: String?
    @Published var favouritePaths: Set<String> = []
    var indexedFavouriteIDs: Set<Int32>?
}

extension AppStore {
    var showsSelects: Bool {
        get { selects.showsSelects }
        set { selects.showsSelects = newValue }
    }
    var selectsDocument: SelectsDocument { selects.document }
    var favouritePaths: Set<String> {
        get { selects.favouritePaths }
        set { selects.favouritePaths = newValue }
    }

    func isFavourite(_ file: SoundFile) -> Bool {
        if let ids = selects.indexedFavouriteIDs { return ids.contains(Int32(file.id)) }
        return selects.favouritePaths.contains(file.url.standardizedFileURL.path)
    }

    func toggleFavourite(_ file: SoundFile) { toggleFavourites([file]) }

    /// Marks every sound unless all of them already are.
    func toggleFavourites(_ files: [SoundFile]) {
        editSelects(files: files, kind: UInt32(WS_SELECTS_FAVOURITE), name: "", enabled: !files.allSatisfy(isFavourite))
    }

    func applySelects(_ document: SelectsDocument) {
        selects.indexedFavouriteIDs = Set(document.sources.filter(\.favourite).compactMap(\.file_id))
        selects.document = document
        selects.favouritePaths = Set(document.sources.filter(\.favourite).map(\.path))
        preferences.set(selects.favouritePaths.sorted(), forKey: favouritesKey)
    }

    func refreshSelects() async {
        guard canUseLibrary, !selects.isEditing else { return }
        let generation = backendWork.generation
        let revision = selectsRevision
        let legacy = selects.favouritePaths.sorted()
        guard let result = await backendWork.run(expectedGeneration: generation, {
            Result { try PortableSelects.snapshot(legacyFavourites: legacy) }
        }), canUseLibrary, generation == backendWork.generation, revision == selectsRevision else { return }
        switch result {
        case .success(let document): applySelects(document)
        case .failure(let error): selects.status = error.localizedDescription
        }
    }

    private func performSelects(onSuccess: @escaping @MainActor () -> Void = {}, _ operation: @escaping @Sendable () throws -> String) {
        guard canUseLibrary, !selects.isEditing else { return }
        selects.isEditing = true
        selectsRevision &+= 1
        let generation = backendWork.generation
        selectsTask = Task {
            defer { selects.isEditing = false; selectsTask = nil }
            let result = await backendWork.run(expectedGeneration: generation) {
                Result { () -> (SelectsDocument, String) in
                    let status = try operation()
                    return (try PortableSelects.snapshot(), status)
                }
            }
            guard canUseLibrary, generation == backendWork.generation, let result else { return }
            switch result {
            case .success(let (document, status)):
                applySelects(document)
                onSuccess()
                selects.status = status
                if selectsFilter != nil { refreshSearch() }
                syncSharedTags()
            case .failure(let error): selects.status = error.localizedDescription
            }
        }
    }

    func waitForSelects() async { await selectsTask?.value }

    func editSelects(file: SoundFile, kind: UInt32, name: String, range: SelectsMembership? = nil, enabled: Bool = true) {
        editSelects(files: [file], kind: kind, name: name, range: range, enabled: enabled)
    }

    func editSelects(files: [SoundFile], kind: UInt32, name: String, range: SelectsMembership? = nil, enabled: Bool = true) {
        let ids = files.map { Int32($0.id) }
        guard !ids.isEmpty else { return }
        performSelects {
            try PortableSelects.edit(files: ids, kind: kind, name: name, range: range, enabled: enabled)
            return String(localized: "Saved in the catalog.")
        }
    }

    func renameSelects(kind: UInt32, from oldName: String, to newName: String) {
        performSelects(onSuccess: { [weak self] in
            guard let self, let filter = self.selectsFilter, filter.kind == kind,
                  filter.name.utf8.elementsEqual(oldName.utf8) else { return }
            self.selectsFilter = SelectsFilter(kind: kind, name: newName)
        }) {
            try PortableSelects.rename(kind: kind, from: oldName, to: newName)
            return String(localized: "Renamed in the catalog.")
        }
    }

    func relinkSelects(_ source: SelectsSource, to file: SoundFile) {
        performSelects {
            guard source.id.withCString({ ws_selects_relink_v1($0, Int32(file.id)) }) == 0 else { throw PortableSelects.failure() }
            return String(localized: "Linked reference; existing annotations were merged.")
        }
    }

    func removeSelectsReference(_ source: SelectsSource) {
        performSelects {
            guard source.id.withCString({ ws_selects_remove_reference_v1($0) }) == 0 else { throw PortableSelects.failure() }
            return String(localized: "Removed saved reference. Audio files stay in place.")
        }
    }

    func browseSelects(kind: UInt32, name: String = "") {
        guard canUseLibrary else { return }
        query = ""
        exampleSource = nil
        selectsFilter = SelectsFilter(kind: kind, name: name)
        lastSearchRequest = ""
        submitSearch(.selects(kind: kind, name: name))
    }

    func exportSelects() {
        guard canUseLibrary, !selects.isEditing else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "WaveSearch-selects.json"
        panel.allowedContentTypes = [.json]
        panel.allowsOtherFileTypes = false
        panel.message = String(localized: "Export tags, collections, saved ranges and favourites. Source audio stays in place.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performSelects { try PortableSelects.writeExport(url); return String(localized: "Exported to \(url.lastPathComponent).") }
    }

    func importSelects() {
        guard canUseLibrary, !selects.isEditing else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        panel.message = String(localized: "Merge a WaveSearch selects JSON file. Existing annotations and unresolved references are preserved.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performSelects { try PortableSelects.importData(PortableSelects.readImport(url)) }
    }
}
