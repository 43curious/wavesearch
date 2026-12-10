import Foundation
import WaveSearchKit
import AppKit
import Combine
import UniformTypeIdentifiers

nonisolated struct SoundFile: Identifiable, Hashable, Sendable {
    let id: Int
    let folderId: Int
    let path: String
    let name: String
    let durationMs: Int
    let contentHash: Int64
    var acousticGroupId: Int64 = 0

    var url: URL { URL(fileURLWithPath: path) }
    var ext: String { url.pathExtension.uppercased() }

    var displayName: String {
        guard let dot = name.lastIndex(of: ".") else { return name }
        return String(name[..<dot])
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var isSidebarVisible = true
    @Published private(set) var keepsLibrariesUpdated = true
    @Published private(set) var libraryWatchStatus = String(localized: "Waiting for available libraries")
    private let watchesLibraries: Bool
    private let watchSource: LibraryWatchSource
    private lazy var libraryWatcher = LibraryWatchCoordinator(source: watchSource) { [weak self] id, rescan in
        guard let self, self.canModifyLibraries, !self.isSearching,
              !PlayerController.shared.isPlaying, !PlayerController.shared.isPreparing,
              !PlayerController.shared.isAnalyzingWaveform,
              let folder = self.folders.first(where: { $0.id == id && !$0.isMissing }) else { return false }
        self.indexFolder(folder, automatic: true, rescan: rescan)
        return self.isMetadataScanning
    }

    @Published var folders: [LibraryFolder] = [] {
        didSet { libraryRoots = Dictionary(folders.map { ($0.id, LibraryRoot($0)) }, uniquingKeysWith: { $1 }) }
    }
    /// Per-folder name and root prefixes, so each result row's location is a
    /// dictionary lookup rather than a folder scan and URL normalization.
    private var libraryRoots: [Int: LibraryRoot] = [:]
    @Published private(set) var isReady = false
    @Published private(set) var isLibraryChanging = false
    @Published private(set) var isShuttingDown = false

    var canUseLibrary: Bool { isReady && !isLibraryChanging && !isShuttingDown }
    var canModifyLibraries: Bool { canUseLibrary && !isMetadataScanning }
    var canRestoreBackup: Bool {
        canModifyLibraries || (!isReady && !ownsBackend && startupTask == nil && lastBackendError != nil
                               && !isLibraryChanging && !isShuttingDown)
    }
    @Published var selectedFolderId: Int? = nil
    @Published var results: [SoundFile] = []
    @Published private(set) var canBrowseMore = false
    @Published var query: String = ""
    @Published var selectedFile: SoundFile? = nil
    /// Scan and refinement status, observed only by status views.
    let progress = IndexingProgress()
    @Published var isMetadataScanning: Bool = false {
        didSet { refinementCoordinator.policyDidChange(); libraryWatcher.wake() }
    }
    @Published var isRefinementPaused: Bool = false {
        didSet {
            preferences.set(isRefinementPaused, forKey: refinementPausedKey)
            refinementCoordinator.policyDidChange()
        }
    }
    @Published var refinementMode: RefinementMode = .balanced
    @Published var isSearching: Bool = false {
        didSet {
            refinementCoordinator.policyDidChange()
            if isSearching { deferAutomaticScan() }
            libraryWatcher.wake()
        }
    }
    @Published var lastBackendError: String? = nil
    @Published private(set) var recoveryStatus: String?
    @Published private(set) var recoveryError: String?
    @Published private(set) var storageUsage: LibraryStorageUsage?
    @Published private(set) var storageError: String?
    @Published private(set) var isRefreshingStorage = false
    private var storageTask: Task<Void, Never>?
    @Published private var exampleSource: SearchRequest.ExampleSource?
    var isExampleSearch: Bool { exampleSource != nil }
    @Published private(set) var exampleSourceName: String = ""
    @Published private(set) var favouritePaths: Set<String> = []

    private var nextFolderId: Int = 1
    private let dbPath: String
    private let backend: LibraryBackend
    private let startsRefinement: Bool
    private let preferences: UserDefaults
    private let backendWork = BlockingWorkRegistry()
    private var ownsBackend = false
    private var startupTask: Task<Void, Never>?
    private var libraryChangeTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    private var availabilityTask: Task<Void, Never>?
    private var availabilityTimer: Task<Void, Never>?
    private var availabilityRefreshRequested = false
    private var availabilityObservers: [NSObjectProtocol] = []
    private let semanticInstallRoot: String
    private let saveKey = "ws_folders_v2"
    private let favouritesKey = "ws_favourites_v1"
    private let refinementModeKey = "ws_refinement_mode_v1"
    private let refinementPausedKey = "ws_refinement_paused_v1"
    private var activeScopes: [Int: URL] = [:]
    private let searchBackend: SearchRequest.Backend
    private let searchRefinementWait: SearchRequest.RefinementWait
    private var currentSearchID: UUID?
    /// Lexical text searches and all other request kinds. A text request that
    /// needs semantic refinement returns its lexical stage with a deadline and
    /// continues on `hybridSearchWorker`, so the next keystroke's lexical search
    /// never waits behind uncancellable text inference.
    private lazy var searchWorker = LatestRequestWorker<SearchRequest, SearchOutcome>(
        operation: { [weak self] request in
            guard let backend = self?.searchBackend else { return SearchOutcome(cancelled: true) }
            if case .text = request.kind {
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(120))
                var lexical = await request.run(lexicalOnly: true, backend: backend)
                guard !Task.isCancelled, !lexical.cancelled, lexical.error == nil, lexical.needsRefinement else { return lexical }
                lexical.refinementDeadline = deadline
                return lexical
            }
            return await request.run(lexicalOnly: false, backend: backend)
        },
        onActivityChange: { [weak self] active in self?.searchActivityChanged(active) }
    )
    private lazy var hybridSearchWorker = LatestRequestWorker<HybridSearchStage, SearchOutcome>(
        operation: { [weak self] stage in
            guard let backend = self?.searchBackend else { return SearchOutcome(cancelled: true) }
            // Filename results publish immediately; only inference waits for
            // typing to settle. Time spent in lexical search counts as quiet time.
            do { try await self?.searchRefinementWait(stage.deadline) }
            catch { return SearchOutcome(cancelled: true) }
            guard !Task.isCancelled else { return SearchOutcome(cancelled: true) }
            return await stage.request.run(lexicalOnly: false, backend: backend)
        },
        onActivityChange: { [weak self] active in self?.searchActivityChanged(active) }
    )
    private var indexTask: Task<Void, Never>?
    private var indexProgressTask: Task<Void, Never>?
    private var indexingGeneration: Int = 0
    private var automaticScanID: Int?
    private var automaticScanDeferred = false
    private var automaticScanRescan = LibraryRescan.full
    private var activeSearchOperations = 0

    private func searchActivityChanged(_ active: Bool) {
        activeSearchOperations += active ? 1 : -1
        refinementCoordinator.policyDidChange()
    }

    private func cancelSearches() {
        searchWorker.cancel()
        hybridSearchWorker.cancel()
    }

    /// Drains lexical work first: a finishing lexical stage can still hand off
    /// its hybrid stage.
    private func drainSearches() async {
        await searchWorker.drain()
        await hybridSearchWorker.drain()
    }
    private var lastSearchRequest: String = ""
    private let refinementCoordinator = BackgroundRefinementCoordinator()
    let modelInstaller: CLAPInstallationController
    private var playerSubscriptions: Set<AnyCancellable> = []

    init(storageDirectory: URL? = nil, backend: LibraryBackend = .live,
         preferences: UserDefaults = .standard, startsRefinement: Bool = true,
         watchesLibraries: Bool = true, watchSource: LibraryWatchSource? = nil,
         searchBackend: @escaping SearchRequest.Backend = { SearchRequest.execute($0, lexicalOnly: $1) },
         searchRefinementWait: @escaping SearchRequest.RefinementWait = { try await SearchRequest.waitForRefinement(until: $0) }) {
        self.searchBackend = searchBackend
        self.searchRefinementWait = searchRefinementWait
        self.backend = backend
        self.preferences = preferences
        self.startsRefinement = startsRefinement
        self.watchesLibraries = watchesLibraries
        self.watchSource = watchSource ?? .live
        keepsLibrariesUpdated = preferences.object(forKey: "ws_watch_libraries_v1") as? Bool ?? true
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let dir = storageDirectory ?? appSupport.appendingPathComponent("WaveSearch")
        dbPath = dir.appendingPathComponent("index.db").path
        semanticInstallRoot = dir.appendingPathComponent("wavesearch-clap").path
        modelInstaller = CLAPInstallationController(root: URL(fileURLWithPath: semanticInstallRoot))
        favouritePaths = Set(preferences.stringArray(forKey: favouritesKey) ?? [])
        refinementMode = RefinementMode(
            rawValue: preferences.string(forKey: refinementModeKey) ?? ""
        ) ?? .balanced
        progress.refinementSnapshot = RefinementSnapshot(mode: refinementMode, activeQueue: nil, blocker: nil)
        isRefinementPaused = preferences.bool(forKey: refinementPausedKey)
        observePlayerActivity()
    }

    deinit {
        // The application delegate owns the async termination barrier. Never
        // perform a blocking close here or race detached work with deallocation.
        let backendStillOpen = ownsBackend
        assert(!backendStillOpen, "Await AppStore.shutdown() before releasing an open store")
    }

    /// Idempotent termination barrier. No new library work is admitted once called.
    func shutdown() async {
        if let shutdownTask { await shutdownTask.value; return }
        isShuttingDown = true
        isReady = false
        currentSearchID = nil
        cancelSearches()
        indexTask?.cancel()
        indexProgressTask?.cancel()
        stopAvailabilityMonitoring()
        libraryWatcher.stop()
        refinementCoordinator.stop()
        modelInstaller.cancel()
        _ = ws_cancel_indexing()
        backendWork.suspend()
        BlockingWorkRegistry.hostFiles.suspend()
        shutdownTask = Task {
            await modelInstaller.cancelAndDrain()
            // Startup/removal retain their ownership until their workers return.
            await startupTask?.value
            await libraryChangeTask?.value
            await refinementCoordinator.stopAndDrain()
            await PlayerController.shared.stopAndDrain()
            await AudioAnalysisRepository.shared.suspendAndDrain()
            await backendWork.suspendAndDrain()
            await BlockingWorkRegistry.hostFiles.suspendAndDrain()
            await indexTask?.value
            await indexProgressTask?.value
            await drainSearches()
            await availabilityTask?.value
            let scopes = Array(activeScopes.values)
            activeScopes.removeAll()
            let close = ownsBackend
            let backend = backend
            await Task.detached(priority: .utility) {
                if close { backend.close() }
                for scope in scopes { backend.releaseScope(scope) }
            }.value
            ownsBackend = false
        }
        await shutdownTask?.value
    }

    var selectedFolderName: String {
        guard let id = selectedFolderId,
              let folder = folders.first(where: { $0.id == id })
        else { return String(localized: "All Libraries") }
        return folder.name
    }

    var totalIndexedFiles: Int {
        folders.reduce(0) { $0 + $1.fileCount }
    }

    func bootstrap() {
        guard !isReady, !isShuttingDown, !isLibraryChanging, startupTask == nil else { return }
        let path = dbPath
        let saved = preferences.data(forKey: saveKey)
        let backend = backend
        startupTask = Task {
            defer { startupTask = nil }
            guard let opened = await backendWork.run({ backend.open(path, saved) }) else { return }
            ownsBackend = opened.opened
            activeScopes = opened.scopes
            guard !isShuttingDown else { return }
            lastBackendError = opened.error
            guard opened.opened else { return }
            folders = opened.folders
            saveFolders() // Persist discovered volume identities for later mount checks.
            nextFolderId = (folders.map(\.id).max() ?? 0) + 1
            isReady = true
            PlayerController.shared.resume()
            await refreshSelects()
            startRefinement()
            startAvailabilityMonitoring()
            updateLibraryWatching()
            modelInstaller.refresh()
            refreshSearch()
        }
    }

    func waitUntilStarted() async { await startupTask?.value }
    func waitForLibraryChange() async { await libraryChangeTask?.value }
    func waitForIndexing() async { await indexTask?.value }

    private func startRefinement() {
        guard startsRefinement, canUseLibrary else { return }
        let environment = ProcessInfo.processInfo.environment
        let modelDirectory = environment["WS_CLAP_MODEL_DIR"]
            ?? URL(fileURLWithPath: semanticInstallRoot).appendingPathComponent("model").path
        #if arch(arm64)
        let defaultRuntime = URL(fileURLWithPath: semanticInstallRoot)
            .appendingPathComponent("onnxruntime-osx-arm64-1.29.0/lib/libonnxruntime.dylib").path
        #else
        let defaultRuntime = ""
        #endif
        let runtime = environment["WS_ORT_LIBRARY"] ?? defaultRuntime
        let configuredThreads = Int32(environment["WS_CLAP_THREADS"] ?? "")
        let threads = max(1, configuredThreads ?? 1)
        refinementCoordinator.start(
            configuration: .init(
                runtimeLibraryPath: runtime,
                modelDirectory: modelDirectory,
                semanticThreads: threads
            ),
            stateProvider: { [weak self] in
                guard let self else {
                    return RefinementPolicyInput(
                        mode: .fastOnly,
                        userPaused: true,
                        metadataScanning: false,
                        searching: false,
                        playing: false,
                        selectedAnalysis: false,
                        thermalConstrained: false,
                        memoryConstrained: false,
                        lowPowerMode: false,
                        onBattery: false,
                        idleSeconds: 0,
                        hasAvailableLibraries: false
                    )
                }
                return self.refinementPolicyInput
            },
            folderProvider: { [weak self] in
                self?.folders.filter { !$0.isMissing }.map { Int32($0.id) } ?? []
            },
            snapshotHandler: { [weak self] snapshot in
                self?.applyRefinementSnapshot(snapshot)
            }
        )
    }

    func installSemanticModel() {
        guard canUseLibrary else { return }
        modelInstaller.install { [weak self] in
            guard let self, self.canUseLibrary else { return }
            self.refinementCoordinator.semanticInstallationDidChange()
        }
    }

    func retrySemanticProvider() {
        guard canUseLibrary else { return }
        refinementCoordinator.semanticInstallationDidChange()
    }

    private var refinementPolicyInput: RefinementPolicyInput {
        RefinementPolicyInput(
            mode: refinementMode,
            userPaused: isRefinementPaused,
            metadataScanning: isMetadataScanning || isLibraryChanging || isShuttingDown,
            searching: isSearching || activeSearchOperations > 0,
            playing: PlayerController.shared.isPlaying,
            selectedAnalysis: PlayerController.shared.isAnalyzingWaveform,
            thermalConstrained: false,
            memoryConstrained: false,
            lowPowerMode: false,
            onBattery: false,
            idleSeconds: 0,
            hasAvailableLibraries: folders.contains { !$0.isMissing }
        )
    }

    /// Scans also write these progress fields directly, so an unchanged snapshot
    /// must still be re-applied. Each field is written only when it differs,
    /// which keeps unchanged snapshots from redrawing the status views.
    private func applyRefinementSnapshot(_ snapshot: RefinementSnapshot) {
        if progress.refinementSnapshot != snapshot { progress.refinementSnapshot = snapshot }
        update(\.waveformUniversalCount, snapshot.waveformReady)
        update(\.waveformPendingCount, snapshot.waveformPending)
        update(\.acousticRefinedCount, snapshot.acousticReady)
        update(\.acousticPendingCount, snapshot.acousticPending)
        update(\.acousticFailedCount, snapshot.acousticFailed)
        update(\.semanticRefinedCount, snapshot.semanticReady)
        update(\.semanticPendingCount, snapshot.semanticPending)
        update(\.semanticFailedCount, snapshot.semanticFailed)
        update(\.semanticAvailable, snapshot.semanticAvailable)
        if !isMetadataScanning { applyRefinementDisplay(snapshot) }
        if let error = snapshot.lastError, lastBackendError != error { lastBackendError = error }
    }

    private func update<Value: Equatable>(_ field: ReferenceWritableKeyPath<IndexingProgress, Value>, _ value: Value) {
        if progress[keyPath: field] != value { progress[keyPath: field] = value }
    }

    /// Shows the refinement state in the header status button.
    private func applyRefinementDisplay(_ snapshot: RefinementSnapshot) {
        update(\.isIndexing, snapshot.isWorking)
        update(\.indexingPhase, snapshot.phase)
        update(\.indexingProgress, snapshot.detail)
        if snapshot.isWorking {
            if progress.indexingStartedAt == nil { progress.indexingStartedAt = Date() }
        } else if progress.indexingStartedAt != nil {
            progress.indexingStartedAt = nil
        }
    }

    private func observePlayerActivity() {
        PlayerController.shared.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                self?.refinementCoordinator.policyDidChange()
                if playing { self?.deferAutomaticScan() }
                self?.libraryWatcher.wake()
            }
            .store(in: &playerSubscriptions)
        PlayerController.shared.$isAnalyzingWaveform
            .removeDuplicates()
            .sink { [weak self] analyzing in
                self?.refinementCoordinator.policyDidChange()
                if analyzing { self?.deferAutomaticScan() }
                self?.libraryWatcher.wake()
            }
            .store(in: &playerSubscriptions)
        PlayerController.shared.$isPreparing
            .removeDuplicates()
            .sink { [weak self] preparing in
                if preparing { self?.deferAutomaticScan() }
                self?.libraryWatcher.wake()
            }
            .store(in: &playerSubscriptions)
    }

    func folderName(for id: Int) -> String {
        folders.first(where: { $0.id == id })?.name ?? String(localized: "Library")
    }

    func libraryLocation(for file: SoundFile) -> String {
        libraryRoots[file.folderId]?.location(of: file) ?? String(localized: "Library")
    }

    func isFavourite(_ file: SoundFile) -> Bool {
        if let indexedFavouriteIDs { return indexedFavouriteIDs.contains(Int32(file.id)) }
        return favouritePaths.contains(file.url.standardizedFileURL.path)
    }

    func toggleFavourite(_ file: SoundFile) {
        editSelects(file: file, kind: UInt32(WS_SELECTS_FAVOURITE), name: "", enabled: !isFavourite(file))
    }

    @Published var showsSelects = false
    @Published private(set) var selectsDocument = SelectsDocument()
    @Published private(set) var isEditingSelects = false
    @Published private(set) var selectsStatus: String?
    @Published private(set) var selectsFilter: SelectsFilter?
    private var selectsTask: Task<Void, Never>?
    private var selectsRevision: UInt64 = 0
    private var indexedFavouriteIDs: Set<Int32>?

    private func applySelects(_ document: SelectsDocument) {
        indexedFavouriteIDs = Set(document.sources.filter(\.favourite).compactMap(\.file_id))
        selectsDocument = document
        favouritePaths = Set(document.sources.filter(\.favourite).map(\.path))
        preferences.set(favouritePaths.sorted(), forKey: favouritesKey)
    }

    func refreshSelects() async {
        guard canUseLibrary, !isEditingSelects else { return }
        let generation = backendWork.generation
        let revision = selectsRevision
        let legacy = favouritePaths.sorted()
        guard let result = await backendWork.run(expectedGeneration: generation, {
            Result { try PortableSelects.snapshot(legacyFavourites: legacy) }
        }), canUseLibrary, generation == backendWork.generation, revision == selectsRevision else { return }
        switch result {
        case .success(let document): applySelects(document)
        case .failure(let error): selectsStatus = error.localizedDescription
        }
    }

    private func performSelects(onSuccess: @escaping @MainActor () -> Void = {}, _ operation: @escaping @Sendable () throws -> String) {
        guard canUseLibrary, !isEditingSelects else { return }
        isEditingSelects = true
        selectsRevision &+= 1
        let generation = backendWork.generation
        selectsTask = Task {
            defer { isEditingSelects = false; selectsTask = nil }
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
                selectsStatus = status
                if selectsFilter != nil { refreshSearch() }
            case .failure(let error): selectsStatus = error.localizedDescription
            }
        }
    }

    func waitForSelects() async { await selectsTask?.value }

    func editSelects(file: SoundFile, kind: UInt32, name: String, range: SelectsMembership? = nil, enabled: Bool = true) {
        performSelects {
            try PortableSelects.edit(file: Int32(file.id), kind: kind, name: name, range: range, enabled: enabled)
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
        submitSearch(.selects(kind: kind, name: name, afterID: 0))
    }

    func exportSelects() {
        guard canUseLibrary, !isEditingSelects else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "WaveSearch-selects.json"
        panel.allowedContentTypes = [.json]
        panel.allowsOtherFileTypes = false
        panel.message = String(localized: "Export tags, collections, saved ranges and favourites. Source audio stays in place.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performSelects { try PortableSelects.writeExport(url); return String(localized: "Exported to \(url.lastPathComponent).") }
    }

    func importSelects() {
        guard canUseLibrary, !isEditingSelects else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        panel.message = String(localized: "Merge a WaveSearch selects JSON file. Existing annotations and unresolved references are preserved.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performSelects { try PortableSelects.importData(PortableSelects.readImport(url)) }
    }

    func addFolder() {
        guard canModifyLibraries else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a sound library folder")
        panel.prompt = String(localized: "Add Library")
        panel.canCreateDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        addFolder(at: url)
    }

    /// The URL normally comes from NSOpenPanel; authorization remains on the worker.
    func addFolder(at url: URL) {
        // The panel can run a nested event loop; recheck admission after it closes.
        guard canModifyLibraries else { return }
        let folder = LibraryFolder(id: nextFolderId, name: url.lastPathComponent, path: url.path)
        nextFolderId += 1
        isLibraryChanging = true
        let backend = backend
        libraryChangeTask = Task {
            guard let access = await backendWork.run({ backend.authorize(folder) }) else {
                isLibraryChanging = false
                libraryChangeTask = nil
                return
            }
            if let scope = access.scope { activeScopes[folder.id] = scope }
            guard !isShuttingDown else { libraryChangeTask = nil; return }
            folders.append(access.folder)
            saveFolders()
            isLibraryChanging = false
            libraryChangeTask = nil
            refinementCoordinator.librariesDidChange()
            updateLibraryWatching()
            refreshAvailability()
            indexFolder(access.folder)
        }
    }

    func removeFolder(_ folder: LibraryFolder) {
        guard canModifyLibraries, folders.contains(where: { $0.id == folder.id }) else { return }
        isLibraryChanging = true
        libraryWatcher.stop()
        currentSearchID = nil
        cancelSearches()
        refinementCoordinator.stop()
        backendWork.suspend()
        BlockingWorkRegistry.hostFiles.suspend()
        let backend = backend
        libraryChangeTask = Task {
            await refinementCoordinator.stopAndDrain()
            await PlayerController.shared.stopAndDrain()
            await AudioAnalysisRepository.shared.suspendAndDrain()
            await backendWork.suspendAndDrain()
            await BlockingWorkRegistry.hostFiles.suspendAndDrain()
            await drainSearches()
            // A quit received while draining should not initiate another mutation.
            guard !isShuttingDown else { libraryChangeTask = nil; return }
            let error = await Task.detached(priority: .utility) { backend.remove(Int32(folder.id)) }.value
            if let error {
                lastBackendError = error
            } else {
                if let scope = activeScopes.removeValue(forKey: folder.id) {
                    await Task.detached(priority: .utility) { backend.releaseScope(scope) }.value
                }
                folders.removeAll { $0.id == folder.id }
                if selectedFolderId == folder.id { selectedFolderId = nil }
                lastBackendError = nil
                saveFolders()
            }
            selectedFile = nil
            isSearching = false
            guard !isShuttingDown else { libraryChangeTask = nil; return }
            await AudioAnalysisRepository.shared.resume()
            // Shutdown waits for this task before its final suspend/drain barrier.
            guard !isShuttingDown else { libraryChangeTask = nil; return }
            backendWork.resume()
            BlockingWorkRegistry.hostFiles.resume()
            PlayerController.shared.resume()
            isLibraryChanging = false
            libraryChangeTask = nil
            startRefinement()
            updateLibraryWatching()
            refreshAvailability()
            refreshSearch()
        }
    }

    var indexURL: URL { URL(fileURLWithPath: dbPath) }
    var recoveryDirectory: URL { indexURL.deletingLastPathComponent().appendingPathComponent("Recovery", isDirectory: true) }
    var exportDirectory: URL { AudioClipStorage.directory }

    private var backupManifest: LibraryBackupManifest {
        let saved = preferences.data(forKey: saveKey).flatMap { try? JSONDecoder().decode([LibraryFolder].self, from: $0) }
        return .init(folders: ownsBackend ? folders : (saved ?? folders), favourites: favouritePaths.sorted())
    }

    func refreshStorage() {
        guard canUseLibrary, storageTask == nil else { return }
        let index = indexURL, exports = exportDirectory, recovery = recoveryDirectory
        isRefreshingStorage = true
        storageTask = Task {
            defer { storageTask = nil; isRefreshingStorage = false }
            let result = await backendWork.run {
                Result { try LibraryRecovery.storage(index: index, exports: exports, recovery: recovery) }
            }
            guard canUseLibrary, let result else { return }
            switch result {
            case .success(let usage): storageUsage = usage; storageError = nil
            case .failure(let error): storageUsage = nil; storageError = error.localizedDescription
            }
        }
    }

    func waitForStorage() async { await storageTask?.value }

    func revealStorage(_ url: URL) {
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }

    func createBackup() {
        guard canModifyLibraries else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Save Backup Here")
        panel.message = String(localized: "Choose where to save a new WaveSearch backup folder. It includes the index, library locations, and favourites. Original audio and exports are stored separately.")
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let destination = parent.appendingPathComponent("WaveSearch-\(UUID().uuidString).wavesearchbackup", isDirectory: true)
        createBackup(at: destination)
    }

    func createBackup(at destination: URL) {
        let manifest = backupManifest
        performRecovery(String(localized: "Creating backup…"), operation: {
            let parent = destination.deletingLastPathComponent()
            let scoped = parent.startAccessingSecurityScopedResource()
            defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
            _ = try LibraryRecovery.checkIntegrity()
            try LibraryRecovery.createBackup(at: destination, manifest: manifest)
            return destination
        }, apply: { [weak self] url in
            self?.recoveryStatus = String(localized: "Backup saved to \(url.path).")
        })
    }

    func restoreBackup() {
        guard canRestoreBackup else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.treatsFilePackagesAsDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose Backup")
        panel.message = String(localized: "Select a WaveSearch backup folder containing catalog.sqlite and manifest.json.")
        guard panel.runModal() == .OK, let source = panel.url, canRestoreBackup else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Restore this backup?")
        alert.informativeText = String(localized: "This replaces the current index, library list, and favourites. WaveSearch will first save a recovery copy of the current catalog. Your original audio and exported clips stay in their locations.")
        alert.addButton(withTitle: String(localized: "Restore"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        restoreBackup(at: source)
    }

    func restoreBackup(at source: URL) {
        let unopened = !ownsBackend
        let index = indexURL
        let previous = backupManifest
        let recovery = recoveryDirectory
        let backend = backend
        performRecovery(String(localized: "Restoring backup…"), allowUnopened: true, operation: {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let manifest = try LibraryRecovery.readManifest(at: source)
            if unopened {
                let safety = try LibraryRecovery.recoverUnopened(at: source, index: index, recovery: recovery, previous: previous)
                let saved = try JSONEncoder().encode(manifest.folders)
                let opened = backend.open(index.path, saved)
                let check: Result<String, Error> = opened.opened
                    ? .success(String(localized: "Recovered catalog passed full integrity checks."))
                    : .failure(RecoveryFailure(message: opened.error ?? String(localized: "Recovered catalog could not open. Retry opening the library.")))
                return (opened, manifest.favourites, safety, check)
            }
            try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
            let safety = recovery.appendingPathComponent("Before-Restore-\(UUID().uuidString).wavesearchbackup")
            try LibraryRecovery.createBackup(at: safety, manifest: previous)
            try LibraryRecovery.restore(at: source)
            // Once published, always return/adopt scopes and host state, even if
            // post-restore diagnostics find inconsistencies in a derived index.
            var opened = LibraryOpenResult(opened: true)
            for folder in manifest.folders {
                var access = backend.authorize(folder)
                access.folder.fileCount = max(0, Int(ws_folder_count(Int32(folder.id))))
                opened.folders.append(access.folder)
                if let scope = access.scope { opened.scopes[folder.id] = scope }
            }
            let check = Result { try LibraryRecovery.checkIntegrity() }
            return (opened, manifest.favourites, safety, check)
        }, apply: { [weak self] opened, favourites, safety, check in
            guard let self else { return }
            ownsBackend = opened.opened
            isReady = opened.opened && !isShuttingDown
            if !opened.opened { lastBackendError = opened.error }
            let scopes = Array(activeScopes.values)
            activeScopes = opened.scopes
            await Task.detached(priority: .utility) {
                for scope in scopes { backend.releaseScope(scope) }
            }.value
            folders = opened.folders
            favouritePaths = Set(favourites)
            preferences.set(favourites, forKey: favouritesKey)
            saveFolders()
            selectedFolderId = nil
            results = []
            exampleSource = nil
            selectsFilter = nil
            selectsDocument = SelectsDocument()
            indexedFavouriteIDs = nil
            await AudioAnalysisRepository.shared.clearMemory()
            recoveryStatus = String(localized: "Restored backup. Previous catalog saved to \(safety.path).")
            if case .failure(let error) = check { recoveryError = error.localizedDescription }
        })
    }

    func checkIntegrity() {
        performRecovery(String(localized: "Checking index integrity…"), operation: { try LibraryRecovery.checkIntegrity() },
                        apply: { [weak self] report in self?.recoveryStatus = report })
    }

    func clearWaveformCache() {
        performRecovery(String(localized: "Deleting waveform cache…"), operation: {
            guard ws_waveform_cache_clear() == 0 else {
                throw RecoveryFailure(message: ifBackendError() ?? String(localized: "Could not delete waveform cache"))
            }
        }, apply: { [weak self] _ in
            await AudioAnalysisRepository.shared.clearMemory()
            self?.recoveryStatus = String(localized: "Waveform cache deleted. Waveforms regenerate when previewed or during background refinement. Freed database space will be reused.")
        })
    }

    func reconnectFolder(_ folder: LibraryFolder) {
        guard canModifyLibraries else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = String(localized: "Reconnect")
        panel.message = String(localized: "Choose the new root of \(folder.name). WaveSearch will re-scan this folder and replace its indexed file list; files absent from this root will leave the index.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        reconnectFolder(folder, to: url)
    }

    func reconnectFolder(_ folder: LibraryFolder, to url: URL) {
        guard folders.contains(where: { $0.id == folder.id }) else { return }
        let newPath = url.standardizedFileURL.path
        guard !folders.contains(where: { $0.id != folder.id && URL(fileURLWithPath: $0.path).standardizedFileURL.path == newPath }) else {
            recoveryError = String(localized: "This folder is already connected as another library.")
            return
        }
        let backend = backend
        performRecovery(String(localized: "Reconnecting \(folder.name)…"), operation: {
            try LibraryRecovery.reconnect(folder, to: url, backend: backend)
        }, apply: { [weak self] access in
            guard let self else { return }
            let oldScope = activeScopes.removeValue(forKey: folder.id)
            if let scope = access.scope { activeScopes[folder.id] = scope }
            if let oldScope { await Task.detached { backend.releaseScope(oldScope) }.value }
            if let index = folders.firstIndex(where: { $0.id == folder.id }) { folders[index] = access.folder }
            let oldRoot = URL(fileURLWithPath: folder.path).standardizedFileURL.path + "/"
            favouritePaths = Set(favouritePaths.map { path in
                path.hasPrefix(oldRoot) ? newPath + "/" + String(path.dropFirst(oldRoot.count)) : path
            })
            preferences.set(favouritePaths.sorted(), forKey: favouritesKey)
            saveFolders()
            recoveryStatus = String(localized: "Reconnected \(folder.name): \(LocalizedText.count(access.folder.fileCount, .sounds)).")
        })
    }

    /// Uses the same shutdown barrier as removal: finish every reader before
    /// changing the catalog, and retain ownership until the blocking call ends.
    private func performRecovery<Value: Sendable>(
        _ status: String, allowUnopened: Bool = false, operation: @escaping @Sendable () throws -> Value,
        apply: @escaping @MainActor (Value) async -> Void
    ) {
        guard canModifyLibraries || (allowUnopened && canRestoreBackup) else { return }
        isLibraryChanging = true
        libraryWatcher.stop()
        recoveryStatus = status
        recoveryError = nil
        currentSearchID = nil
        cancelSearches()
        refinementCoordinator.stop()
        backendWork.suspend()
        BlockingWorkRegistry.hostFiles.suspend()
        libraryChangeTask = Task {
            defer { libraryChangeTask = nil }
            await refinementCoordinator.stopAndDrain()
            await PlayerController.shared.stopAndDrain()
            await AudioAnalysisRepository.shared.suspendAndDrain()
            await backendWork.suspendAndDrain()
            await BlockingWorkRegistry.hostFiles.suspendAndDrain()
            await drainSearches()
            guard !isShuttingDown else { return }
            let result = await Task.detached(priority: .utility) { Result { try operation() } }.value
            switch result {
            case .success(let value):
                lastBackendError = nil
                await apply(value)
            case .failure(let error):
                recoveryStatus = nil
                recoveryError = error.localizedDescription
                lastBackendError = error.localizedDescription
            }
            selectedFile = nil
            isSearching = false
            guard !isShuttingDown else { return }
            await AudioAnalysisRepository.shared.resume()
            guard !isShuttingDown else { return }
            backendWork.resume()
            BlockingWorkRegistry.hostFiles.resume()
            PlayerController.shared.resume()
            isLibraryChanging = false
            startRefinement()
            updateLibraryWatching()
            if isReady { startAvailabilityMonitoring() }
            refreshAvailability()
            refreshSearch()
            refreshStorage()
        }
    }

    func indexFolder(_ folder: LibraryFolder, deep: Bool = false, automatic: Bool = false, rescan: LibraryRescan = .full) {
        guard canModifyLibraries, !folder.isMissing else { return }
        libraryWatcher.discard(folder.id)
        automaticScanID = automatic ? folder.id : nil
        automaticScanRescan = rescan
        automaticScanDeferred = false

        indexingGeneration &+= 1
        let generation = indexingGeneration
        _ = ws_cancel_refinement()
        refinementCoordinator.policyDidChange()
        let operationStart = Date()
        let isReindex = folder.fileCount > 0
        progress.isIndexing = true
        isMetadataScanning = true
        progress.indexingStartedAt = operationStart
        progress.indexingDiscoveredCount = 0
        // A subtree scan visits an unknown share of the library.
        let partial = rescan != .full && !deep
        progress.indexingExpectedCount = partial ? 0 : UInt64(max(folder.fileCount, 0))
        progress.acousticRefinedCount = 0
        progress.acousticPendingCount = 0
        progress.acousticFailedCount = 0
        progress.semanticRefinedCount = 0
        progress.semanticPendingCount = 0
        progress.semanticFailedCount = 0
        progress.indexingPhase = deep ? String(localized: "Deep-scanning library") : String(localized: "Scanning library")
        progress.indexingProgress = partial
            ? String(localized: "Updating changed folders in \(folder.name)…")
            : deep
            ? String(localized: "Deep re-indexing \(folder.name)…")
            : (isReindex ? String(localized: "Re-indexing \(folder.name)…") : String(localized: "Indexing \(folder.name)…"))
        lastBackendError = nil
        startIndexProgressPolling()

        let fid = Int32(folder.id)
        let path = folder.path
        let folderName = folder.name
        let favourites = Array(favouritePaths)
        let selected = selectedFile
        let backend = backend

        indexTask = Task {
            defer {
                if generation == indexingGeneration { automaticScanID = nil }
            }
            var scanFolder = folder
            // A bookmark unavailable at startup may become resolvable after mount.
            if activeScopes[folder.id] == nil,
               let access = await backendWork.run({ backend.authorize(folder) }) {
                scanFolder = access.folder
                if let scope = access.scope { activeScopes[folder.id] = scope }
                if !isShuttingDown, let index = folders.firstIndex(where: { $0.id == folder.id }) {
                    folders[index].bookmark = access.folder.bookmark
                    folders[index].volumeUUID = access.folder.volumeUUID
                    folders[index].isMissing = access.folder.isMissing
                    saveFolders()
                    updateLibraryWatching()
                }
            }
            let accessURL = activeScopes[folder.id]
            let expectedFolder = scanFolder
            let scan = await backendWork.run(priority: automatic ? .utility : .userInitiated) { () -> LibraryScanResult in
                guard !Task.isCancelled else { return .init(result: -1, count: 0, error: "Cancelled") }
                let scoped = accessURL?.startAccessingSecurityScopedResource() ?? false
                defer { if scoped { accessURL?.stopAccessingSecurityScopedResource() } }
                guard backend.availability([expectedFolder]).first?.isMissing == false else {
                    return .init(result: -1, count: 0, error: String(localized: "Library is unavailable or its volume changed; previous index preserved"))
                }
                guard !Task.isCancelled else { return .init(result: -1, count: 0, error: "Cancelled") }
                return backend.scan(fid, path, deep, rescan, favourites, selected?.id)
            }

            guard !isShuttingDown, generation == indexingGeneration else { return }
            guard let scan else {
                isMetadataScanning = false
                progress.isIndexing = false
                indexTask = nil
                indexProgressTask?.cancel()
                return
            }
            guard scan.result == 0, scan.count >= 0 else {
                progress.isIndexing = false
                isMetadataScanning = false
                indexTask = nil
                indexProgressTask?.cancel()
                indexProgressTask = nil
                progress.indexingPhase = scan.error == "Cancelled"
                    ? (automaticScanDeferred ? String(localized: "Waiting for foreground work") : String(localized: "Cancelled")) : String(localized: "Index failed")
                if scan.error == "Cancelled" {
                    progress.indexingProgress = automaticScanDeferred
                        ? String(localized: "File changes remain queued until foreground work finishes")
                        : String(localized: "Index cancelled; previous searchable index preserved")
                } else {
                    lastBackendError = scan.error ?? String(localized: "Unknown backend error")
                    progress.indexingProgress = String(localized: "Index failed for \(folderName)")
                }
                if automatic, scan.error != "Cancelled" { libraryWatcher.retry(folder.id) }
                clearIndexingDisplay(after: .seconds(4), operationStart: operationStart)
                return
            }

            isMetadataScanning = false
            indexTask = nil
            indexProgressTask?.cancel()
            indexProgressTask = nil
            progress.indexingDiscoveredCount = UInt64(scan.count)
            progress.indexingExpectedCount = UInt64(scan.count)
            if let idx = folders.firstIndex(where: { $0.id == Int(fid) }) {
                folders[idx].fileCount = Int(scan.count)
            }
            // Only update favourites still present: a user may toggle one while
            // the scan runs. Missing references remain portable/user-owned state.
            for (oldPath, newPath) in scan.favouriteMoves where favouritePaths.contains(oldPath) {
                favouritePaths.remove(oldPath)
                favouritePaths.insert(newPath)
            }
            preferences.set(favouritePaths.sorted(), forKey: favouritesKey)
            if selectedFile?.id == selected?.id, var current = scan.selectedFile {
                if current.contentHash == selectedFile?.contentHash || current.path != selectedFile?.path {
                    current.acousticGroupId = selectedFile?.acousticGroupId ?? 0
                }
                selectedFile = current
                PlayerController.shared.relocate(current)
            }
            // Searchability is the foreground completion boundary. Expensive
            // refinement continues one file at a time at background priority.
            saveFolders()
            refreshSearch()
            progress.indexingPhase = String(localized: "Search ready")
            progress.indexingProgress = String(localized: "\(folderName) is searchable; background refinement follows the selected mode")
            refinementCoordinator.librariesDidChange()
            refinementCoordinator.policyDidChange()
        }
    }

    func setRefinementMode(_ mode: RefinementMode) {
        guard refinementMode != mode else { return }
        refinementMode = mode
        preferences.set(mode.rawValue, forKey: refinementModeKey)
        if mode == .fastOnly { _ = ws_cancel_refinement() }
        refinementCoordinator.policyDidChange()
        refinementCoordinator.wake()
    }

    func pauseBackgroundRefinement() {
        guard !isMetadataScanning, refinementMode != .fastOnly else { return }
        isRefinementPaused = true
    }

    func resumeBackgroundRefinement() {
        guard !isMetadataScanning else { return }
        isRefinementPaused = false
        refinementCoordinator.wake()
    }

    func cancelIndexing() {
        if isMetadataScanning {
            automaticScanDeferred = false
            for folder in folders { libraryWatcher.discard(folder.id) }
            indexTask?.cancel()
            _ = ws_cancel_indexing()
            progress.indexingPhase = String(localized: "Cancelling scan")
            progress.indexingProgress = String(localized: "Cancelling; the previous searchable snapshot will be preserved…")
        } else {
            pauseBackgroundRefinement()
        }
    }

    private func startIndexProgressPolling() {
        indexProgressTask?.cancel()
        indexProgressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let registry = self?.backendWork else { return }
                let discovered = await registry.run { () -> UInt64? in
                    var status = WSOperationStatus()
                    status.struct_size = UInt32(MemoryLayout<WSOperationStatus>.size)
                    return ws_operation_status(&status) == 0 ? status.discovered_count : nil
                }
                guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
                if let discovered = discovered ?? nil { self.progress.indexingDiscoveredCount = max(self.progress.indexingDiscoveredCount, discovered) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func clearIndexingDisplay(after delay: Duration, operationStart: Date) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !self.progress.isIndexing, self.progress.indexingStartedAt == operationStart else { return }
            // Return to the refinement state instead of blanking the status
            // button, which would hide it until the next snapshot changed.
            self.progress.indexingDiscoveredCount = 0
            self.progress.indexingExpectedCount = 0
            self.applyRefinementDisplay(self.progress.refinementSnapshot)
        }
    }

    @Published private(set) var categoryFacets: [CategoryFacet] = []

    func refreshCategories() async {
        guard canUseLibrary else { return }
        let folder = selectedFolderId.map(Int32.init) ?? -1
        guard let facets = await backendWork.run({ CategoryFacet.load(folder: folder) }),
              canUseLibrary, folder == (selectedFolderId.map(Int32.init) ?? -1) else { return }
        switch facets {
        case .success(let values): categoryFacets = values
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

    private func submitSearch(_ kind: SearchRequest.Kind) {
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

    func setKeepsLibrariesUpdated(_ enabled: Bool) {
        keepsLibrariesUpdated = enabled
        preferences.set(enabled, forKey: "ws_watch_libraries_v1")
        updateLibraryWatching()
    }

    private func deferAutomaticScan() {
        guard isMetadataScanning, let id = automaticScanID,
              let folder = folders.first(where: { $0.id == id }) else { return }
        automaticScanDeferred = true
        libraryWatcher.mark([folder.id: automaticScanRescan])
        indexTask?.cancel()
        _ = ws_cancel_indexing()
        progress.indexingPhase = String(localized: "Waiting for foreground work")
        progress.indexingProgress = String(localized: "File changes remain queued until foreground work finishes")
    }

    private func updateLibraryWatching() {
        guard watchesLibraries, keepsLibrariesUpdated, canUseLibrary else {
            libraryWatcher.stop()
            libraryWatchStatus = String(localized: "Automatic watching is off. Use Re-index to refresh a library.")
            return
        }
        libraryWatcher.update(folders)
        libraryWatchStatus = libraryWatcher.isWatching
            ? String(localized: "File changes are coalesced and scanned when foreground work is idle. Manual Re-index and Deep Re-index remain available.")
            : folders.contains(where: { !$0.isMissing })
                ? String(localized: "File watching is unavailable. Use Re-index to refresh libraries, or toggle this setting to retry.")
                : String(localized: "Waiting for available libraries")
    }

    private func startAvailabilityMonitoring() {
        guard availabilityTimer == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didWakeNotification] {
            availabilityObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshAvailability()
                    if name == NSWorkspace.didWakeNotification { self?.libraryWatcher.requestFullReconciliation() }
                }
            })
        }
        availabilityTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.refreshAvailability()
            }
        }
        refreshAvailability()
    }

    private func stopAvailabilityMonitoring() {
        availabilityTimer?.cancel()
        availabilityTimer = nil
        availabilityTask?.cancel()
        availabilityRefreshRequested = false
        let center = NSWorkspace.shared.notificationCenter
        for observer in availabilityObservers { center.removeObserver(observer) }
        availabilityObservers.removeAll()
    }

    /// Coalesces mount/wake/timer requests into one active probe plus one refresh.
    func refreshAvailability() {
        guard canUseLibrary else { return }
        availabilityRefreshRequested = true
        guard availabilityTask == nil else { return }
        let backend = backend
        availabilityTask = Task {
            defer { availabilityTask = nil }
            while availabilityRefreshRequested, canUseLibrary, !Task.isCancelled {
                availabilityRefreshRequested = false
                let snapshot = folders
                guard let observations = await backendWork.run({ backend.availability(snapshot) }) else { return }
                guard canUseLibrary, !Task.isCancelled else { return }
                var changed = false
                for observation in observations {
                    // A response for an older path must never mark a replacement root missing.
                    guard let index = folders.firstIndex(where: { $0.id == observation.id && $0.path == observation.path }),
                          folders[index].isMissing != observation.isMissing else { continue }
                    folders[index].isMissing = observation.isMissing
                    changed = true
                }
                if changed { refinementCoordinator.librariesDidChange(); updateLibraryWatching() }
            }
        }
    }

    func waitForAvailability() async { await availabilityTask?.value }

    private func saveFolders() {
        guard let data = try? JSONEncoder().encode(folders) else { return }
        preferences.set(data, forKey: saveKey)
        nextFolderId = (folders.map(\.id).max() ?? 0) + 1
    }

}

nonisolated func ifBackendError() -> String? {
    guard let ptr = ws_last_error_message() else { return nil }
    let message = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
    return message.isEmpty ? nil : message
}

/// A library's display name and root prefixes for result locations.
private struct LibraryRoot {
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
