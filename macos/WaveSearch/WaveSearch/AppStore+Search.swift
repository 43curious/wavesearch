import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppStore {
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
        lastSearchRequest = ""
        Task { await refreshCategories(); await refreshSelects() }
        if let filter = selectsFilter {
            submitSearch(.selects(kind: filter.kind, name: filter.name, afterID: 0))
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
            applyResults([])
        } else {
            submitSearch(trimmed.isEmpty ? .browse : .text(trimmed))
        }
    }

    func loadMore() {
        if let filter = selectsFilter, canUseLibrary, canBrowseMore, !isSearching, let after = results.last {
            submitSearch(.selects(kind: filter.kind, name: filter.name, afterID: Int32(after.id)))
            return
        }
        guard canBrowseMore, !isSearching, !isExampleSearch,
              query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selectedFolderId != nil, let after = results.last else { return }
        submitSearch(.browseMore(after: after))
    }

    func submitSearch(_ kind: SearchRequest.Kind) {
        let append: Bool
        switch kind {
        case .browseMore: append = true
        case .selects(_, _, let afterID): append = afterID > 0
        default: append = false
        }
        canBrowseMore = false
        currentSearchID = nil
        cancelSearches()
        guard let request = SearchRequest(kind: kind, folderID: selectedFolderId.map(Int32.init) ?? -1) else {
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
            applyResults(append ? results + outcome.files : outcome.files, deferAutoSelect: !final)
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
        PlayerController.shared.load(file, autoplay: autoplay)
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

    func revealSelectedResult() {
        guard let selectedFile else { return }
        NSWorkspace.shared.selectFile(selectedFile.path, inFileViewerRootedAtPath: "")
    }

    private func applyResults(_ files: [SoundFile], deferAutoSelect: Bool = false) {
        results = files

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
