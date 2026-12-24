import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

/// Query, scope, results and the selected sound, published separately from
/// `AppStore` so sidebar, library and lifecycle mutations do not invalidate
/// the results list or player views.
@MainActor
final class SearchState: ObservableObject {
    @Published var query = ""
    @Published var results: [SoundFile] = []
    @Published var canBrowseMore = false
    @Published fileprivate(set) var total = 0
    @Published fileprivate(set) var isApproximate = false
    @Published var order = ResultOrder()
    /// The sound in the player, one of the selected rows.
    @Published var selectedFile: SoundFile? {
        didSet {
            guard let id = selectedFile?.id else { selectedIDs = []; return }
            if !selectedIDs.contains(id) { selectedIDs = [id] }
        }
    }
    @Published fileprivate(set) var selectedIDs: Set<Int> = []

    /// Every selected sound in list order.
    var selectedFiles: [SoundFile] {
        guard selectedIDs.count > 1 else { return selectedFile.map { [$0] } ?? [] }
        return results.filter { selectedIDs.contains($0.id) }
    }

    /// What an action on `file` applies to: the selection when it is part of it.
    func targets(of file: SoundFile) -> [SoundFile] {
        selectedIDs.contains(file.id) ? selectedFiles : [file]
    }
    @Published var isSearching = false
    @Published var selectedFolderId: Int?
    @Published var exampleSource: SearchRequest.ExampleSource?
    @Published var exampleSourceName = ""
    @Published var selectsFilter: SelectsFilter?
    /// Per-folder name and root prefixes, so each result row's location is a
    /// dictionary lookup rather than a folder scan and URL normalization.
    @Published private var libraryRoots: [Int: LibraryRoot] = [:]

    var isExampleSearch: Bool { exampleSource != nil }

    /// Republishes only when a library's name or root changes, not its file count.
    func updateLibraryRoots(_ folders: [LibraryFolder]) {
        let roots = Dictionary(folders.map { ($0.id, LibraryRoot($0)) }, uniquingKeysWith: { $1 })
        if roots != libraryRoots { libraryRoots = roots }
    }

    func libraryLocation(for file: SoundFile) -> String {
        libraryRoots[file.folderId]?.location(of: file) ?? String(localized: "Library")
    }
}

extension AppStore {
    var query: String {
        get { search.query }
        set { search.query = newValue }
    }
    var results: [SoundFile] {
        get { search.results }
        set { search.results = newValue }
    }
    var canBrowseMore: Bool {
        get { search.canBrowseMore }
        set { search.canBrowseMore = newValue }
    }
    var selectedFile: SoundFile? {
        get { search.selectedFile }
        set { search.selectedFile = newValue }
    }
    var isSearching: Bool {
        get { search.isSearching }
        set {
            search.isSearching = newValue
            refinementCoordinator.policyDidChange()
            if newValue { deferAutomaticScan() }
            libraryWatcher.wake()
        }
    }
    var selectedFolderId: Int? {
        get { search.selectedFolderId }
        set { search.selectedFolderId = newValue }
    }
    var exampleSource: SearchRequest.ExampleSource? {
        get { search.exampleSource }
        set { search.exampleSource = newValue }
    }
    var exampleSourceName: String {
        get { search.exampleSourceName }
        set { search.exampleSourceName = newValue }
    }
    var selectsFilter: SelectsFilter? {
        get { search.selectsFilter }
        set { search.selectsFilter = newValue }
    }
    var isExampleSearch: Bool { search.isExampleSearch }

    func libraryLocation(for file: SoundFile) -> String { search.libraryLocation(for: file) }

    func refreshCategories() async {
        guard canUseLibrary else { return }
        let folder = selectedFolderId.map(Int32.init) ?? -1
        guard let facets = await backendWork.run({ CategoryFacet.load(folder: folder) }),
              canUseLibrary, folder == (selectedFolderId.map(Int32.init) ?? -1) else { return }
        switch facets {
        case .success(let values): settings.categoryFacets = values
        case .failure(let error): lastBackendError = error.localizedDescription
        }
    }

    func searchCategory(_ catID: String) {
        let text = query.split(whereSeparator: { $0.isWhitespace }).filter { !$0.hasPrefix("cat:") }.joined(separator: " ")
        search((text.isEmpty ? "" : text + " ") + "cat:" + catID)
    }

    func refreshSearch() {
        Task { await refreshCategories(); await refreshSelects() }
        refreshResults()
    }

    private func refreshResults() {
        lastSearchRequest = ""
        if let filter = selectsFilter {
            submitSearch(.selects(kind: filter.kind, name: filter.name))
        } else if let exampleSource {
            submitSearch(.example(exampleSource))
        } else {
            search(query)
        }
    }

    func search(_ q: String) {
        let wasExampleSearch = isExampleSearch
        selectsFilter = nil
        exampleSource = nil
        query = q
        guard canUseLibrary else { return }
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestKey = "\(selectedFolderId ?? -1)|\(trimmed)"
        guard requestKey != lastSearchRequest else { return }
        lastSearchRequest = requestKey

        if trimmed.isEmpty, selectedFolderId == nil {
            currentSearchID = nil
            cancelSearches()
            isSearching = false
            if wasExampleSearch { lastBackendError = nil }
            search.total = 0
            applyResults([])
        } else {
            submitSearch(trimmed.isEmpty ? .browse : .text(trimmed))
        }
        searches.settle(trimmed) { [weak self] in
            guard let self else { return false }
            return query == q && !isSearching && search.total > 0
        }
    }

    func loadMore() {
        guard canUseLibrary, canBrowseMore, !isSearching, !isExampleSearch else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: SearchRequest.Kind = if let filter = selectsFilter { .selects(kind: filter.kind, name: filter.name) }
            else { text.isEmpty ? .browse : .text(text) }
        submitSearch(kind, offset: nextResultOffset)
    }

    /// Sorts by a column, reverses it, then returns to relevance.
    func sortResults(by sort: ResultSort) {
        guard canUseLibrary, !isExampleSearch else { return }
        search.order = search.order.next(sort)
        search.order.save(preferences)
        refreshResults()
    }

    func submitSearch(_ kind: SearchRequest.Kind, offset: Int = 0) {
        let append = offset > 0
        canBrowseMore = false
        currentSearchID = nil
        cancelSearches()
        guard let request = SearchRequest(kind: kind, folderID: selectedFolderId.map(Int32.init) ?? -1,
                                          order: search.order, offset: offset) else {
            lastBackendError = ifBackendError() ?? String(localized: "Unable to allocate search request")
            lastSearchRequest = ""
            isSearching = false
            return
        }
        currentSearchID = request.id
        if !isSearching { isSearching = true }
        if lastBackendError != nil { lastBackendError = nil }
        searchWorker.submit(request, cancel: { request.cancel() }) { [weak self] outcome in
            guard let self else { return }
            guard let deadline = outcome.refinementDeadline else {
                publishSearch(outcome, requestID: request.id, final: true, append: append)
                return
            }
            publishSearch(outcome, requestID: request.id, final: false)
            guard currentSearchID == request.id else { return }
            hybridSearchWorker.submit(HybridSearchStage(request: request, deadline: deadline), cancel: { request.cancel() }) { [weak self] outcome in
                self?.publishSearch(outcome, requestID: request.id, final: true)
            }
        }
    }

    private func publishSearch(_ outcome: SearchOutcome, requestID: UUID, final: Bool, append: Bool = false) {
        guard canUseLibrary, currentSearchID == requestID, !outcome.cancelled else { return }
        if let name = outcome.exampleSourceName, exampleSourceName != name { exampleSourceName = name }
        if let error = outcome.error {
            if lastBackendError != error { lastBackendError = error } // Keep the lexical stage if optional hybrid work fails.
            if append, !canBrowseMore { canBrowseMore = true }
        } else {
            if append {
                // A catalog change between two pages can repeat a file.
                let loaded = Set(results.map(\.id))
                applyResults(results + outcome.files.filter { !loaded.contains($0.id) })
            } else {
                applyResults(outcome.files, deferAutoSelect: !final)
            }
            nextResultOffset = (append ? nextResultOffset : 0) + SearchRequest.pageSize
            if search.total != outcome.total { search.total = outcome.total }
            if search.isApproximate != outcome.approximate { search.isApproximate = outcome.approximate }
            if canBrowseMore != outcome.hasMore { canBrowseMore = outcome.hasMore }
        }
        if final, isSearching { isSearching = false }
    }

    func waitForSearch() async { await drainSearches() }

    var selectedResultIndex: Int? {
        guard let selectedFile else { return nil }
        return results.firstIndex(of: selectedFile)
    }

    func selectFile(_ file: SoundFile, autoplay: Bool? = nil) {
        guard canUseLibrary else { return }
        selectedFile = file
        if search.selectedIDs != [file.id] { search.selectedIDs = [file.id] }
        PlayerController.shared.load(file, autoplay: autoplay)
    }

    /// Selects the rows a click or Shift-arrow chose. The last one added goes to the player.
    func selectRows(_ ids: Set<Int>) {
        guard canUseLibrary, !ids.isEmpty, ids != search.selectedIDs else { return }
        let added = ids.subtracting(search.selectedIDs)
        let keepsCurrent = added.count != 1 && selectedFile.map { ids.contains($0.id) } == true
        if !keepsCurrent, let file = results.first(where: { added.count == 1 ? added.contains($0.id) : ids.contains($0.id) }) {
            selectFile(file, autoplay: ids.count > 1 ? false : nil)
        }
        search.selectedIDs = ids
    }

    func chooseSearchExample() {
        guard canUseLibrary else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        panel.message = String(localized: "Choose an audio clip to find acoustic matches. Compressed examples must be 60 seconds or less.")
        panel.prompt = String(localized: "Find Similar")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        searchByExample(url: url)
    }

    func searchByExample(_ file: SoundFile) {
        startExampleSearch(.indexed(Int32(file.id)), name: file.url.deletingPathExtension().lastPathComponent)
    }

    /// Both file-panel and drop submissions enter the same replaceable worker.
    @discardableResult
    func acceptSearchExamples(_ urls: [URL]) -> Bool {
        guard canUseLibrary else { return false }
        guard urls.count == 1, let url = urls.first, url.isFileURL else {
            lastBackendError = String(localized: "Drop one audio file to find similar sounds.")
            return false
        }
        searchByExample(url: url)
        return true
    }

    func searchByExample(url: URL) {
        startExampleSearch(.external(url), name: url.deletingPathExtension().lastPathComponent)
    }

    private func startExampleSearch(_ source: SearchRequest.ExampleSource, name: String) {
        guard canUseLibrary else { return }
        lastSearchRequest = ""
        selectsFilter = nil
        exampleSource = source
        exampleSourceName = name
        query = ""
        submitSearch(.example(source))
    }

    func selectResult(at index: Int, autoplay: Bool? = nil) {
        guard !results.isEmpty else { return }
        let clamped = min(max(index, 0), results.count - 1)
        let file = results[clamped]
        selectFile(file, autoplay: autoplay)
    }

    func selectNextResult() {
        selectResult(at: (selectedResultIndex ?? -1) + 1)
    }

    func selectPreviousResult() {
        selectResult(at: (selectedResultIndex ?? results.count) - 1)
    }

    func selectFirstResult() {
        selectResult(at: 0)
    }

    func selectLastResult() {
        selectResult(at: results.count - 1)
    }

    func playSelectedResult() {
        if selectedFile == nil { selectFirstResult() }
        PlayerController.shared.playFromSelectionStart()
    }

    func revealSelectedResult() { reveal(search.selectedFiles) }

    func reveal(_ files: [SoundFile]) {
        guard !files.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(files.map(\.url))
    }

    private func applyResults(_ files: [SoundFile], deferAutoSelect: Bool = false) {
        results = files
        if search.selectedIDs.count > 1 {
            let loaded = search.selectedIDs.intersection(files.map(\.id))
            if loaded != search.selectedIDs { search.selectedIDs = loaded }
        }

        if let selectedFile, files.contains(selectedFile) {
            return
        }

        // Wait for the final hybrid stage before auto-loading result #1 into
        // PlayerController so typing does not restart playback/waveforms twice.
        if deferAutoSelect { return }

        if let first = files.first {
            selectFile(first)
        } else {
            selectedFile = nil
            PlayerController.shared.stop()
        }
    }
}

/// A library's display name and root prefixes for result locations.
private struct LibraryRoot: Equatable {
    let name: String
    let root: String
    let normalizedPath: String
    let normalizedRoot: String

    init(_ folder: LibraryFolder) {
        name = folder.name
        root = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        normalizedPath = URL(fileURLWithPath: folder.path, isDirectory: true).standardizedFileURL.path
        normalizedRoot = normalizedPath.hasSuffix("/") ? normalizedPath : normalizedPath + "/"
    }

    /// The library name plus the file's parent directory relative to the root.
    func location(of file: SoundFile) -> String {
        if file.path.hasPrefix(root) {
            let relative = file.path.dropFirst(root.count)
            guard let slash = relative.lastIndex(of: "/") else { return name }
            let dir = relative[..<slash]
            return dir.isEmpty ? name : "\(name)/\(dir)"
        }
        // Paths that differ only by normalization (for example `..` or a
        // missing trailing slash) still resolve against the library root.
        let parent = file.url.deletingLastPathComponent().standardizedFileURL.path
        guard parent != normalizedPath, parent.hasPrefix(normalizedRoot) else { return name }
        let relative = String(parent.dropFirst(normalizedRoot.count))
        return relative.isEmpty ? name : "\(name)/\(relative)"
    }
}
