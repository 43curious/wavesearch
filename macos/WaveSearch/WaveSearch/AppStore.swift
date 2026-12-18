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
    let watchesLibraries: Bool
    private let watchSource: LibraryWatchSource
    lazy var libraryWatcher = LibraryWatchCoordinator(source: watchSource) { [weak self] id, rescan in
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
    @Published var isReady = false
    @Published var isLibraryChanging = false
    @Published private(set) var isShuttingDown = false

    var canUseLibrary: Bool { isReady && !isLibraryChanging && !isShuttingDown }
    var canModifyLibraries: Bool { canUseLibrary && !isMetadataScanning }
    var canRestoreBackup: Bool {
        canModifyLibraries || (!isReady && !ownsBackend && startupTask == nil && lastBackendError != nil
                               && !isLibraryChanging && !isShuttingDown)
    }
    @Published var selectedFolderId: Int? = nil
    @Published var results: [SoundFile] = []
    @Published var canBrowseMore = false
    @Published var query: String = ""
    @Published var selectedFile: SoundFile? = nil
    /// Focused state slices observed only by the views that render them so
    /// unrelated mutations never invalidate the results list or player views.
    let progress = IndexingProgress()
    let selects = SelectsState()
    let recovery = RecoveryState()
    let settings = SettingsState()
    @Published var isMetadataScanning: Bool = false {
        didSet { refinementCoordinator.policyDidChange(); libraryWatcher.wake() }
    }
    @Published var isSearching: Bool = false {
        didSet {
            refinementCoordinator.policyDidChange()
            if isSearching { deferAutomaticScan() }
            libraryWatcher.wake()
        }
    }
    @Published var lastBackendError: String? = nil
    @Published var exampleSource: SearchRequest.ExampleSource?
    var isExampleSearch: Bool { exampleSource != nil }
    @Published var exampleSourceName: String = ""
    @Published var selectsFilter: SelectsFilter?

    var storageTask: Task<Void, Never>?
    var selectsTask: Task<Void, Never>?
    var selectsRevision: UInt64 = 0
    var nextFolderId: Int = 1
    let dbPath: String
    let backend: LibraryBackend
    private let startsRefinement: Bool
    let preferences: UserDefaults
    let backendWork = BlockingWorkRegistry()
    var ownsBackend = false
    private var startupTask: Task<Void, Never>?
    var libraryChangeTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    var availabilityTask: Task<Void, Never>?
    var availabilityTimer: Task<Void, Never>?
    var availabilityRefreshRequested = false
    var availabilityObservers: [NSObjectProtocol] = []
    private let semanticInstallRoot: String
    let saveKey = "ws_folders_v2"
    let favouritesKey = "ws_favourites_v1"
    let refinementModeKey = "ws_refinement_mode_v1"
    let refinementPausedKey = "ws_refinement_paused_v1"
    var activeScopes: [Int: URL] = [:]
    private let searchBackend: SearchRequest.Backend
    private let searchRefinementWait: SearchRequest.RefinementWait
    var currentSearchID: UUID?
    /// Lexical text searches and all other request kinds. A text request that
    /// needs semantic refinement returns its lexical stage with a deadline and
    /// continues on `hybridSearchWorker`, so the next keystroke's lexical search
    /// never waits behind uncancellable text inference.
    lazy var searchWorker = LatestRequestWorker<SearchRequest, SearchOutcome>(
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
    lazy var hybridSearchWorker = LatestRequestWorker<HybridSearchStage, SearchOutcome>(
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
    var indexTask: Task<Void, Never>?
    var indexProgressTask: Task<Void, Never>?
    var indexingGeneration: Int = 0
    var automaticScanID: Int?
    var automaticScanDeferred = false
    var automaticScanRescan = LibraryRescan.full
    private var activeSearchOperations = 0

    private func searchActivityChanged(_ active: Bool) {
        activeSearchOperations += active ? 1 : -1
        refinementCoordinator.policyDidChange()
    }

    func cancelSearches() {
        searchWorker.cancel()
        hybridSearchWorker.cancel()
    }

    /// Drains lexical work first: a finishing lexical stage can still hand off
    /// its hybrid stage.
    func drainSearches() async {
        await searchWorker.drain()
        await hybridSearchWorker.drain()
    }
    var lastSearchRequest: String = ""
    let refinementCoordinator = BackgroundRefinementCoordinator()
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
        settings.keepsLibrariesUpdated = preferences.object(forKey: "ws_watch_libraries_v1") as? Bool ?? true
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let dir = storageDirectory ?? appSupport.appendingPathComponent("WaveSearch")
        dbPath = dir.appendingPathComponent("index.db").path
        semanticInstallRoot = dir.appendingPathComponent("wavesearch-clap").path
        modelInstaller = CLAPInstallationController(root: URL(fileURLWithPath: semanticInstallRoot))
        selects.favouritePaths = Set(preferences.stringArray(forKey: favouritesKey) ?? [])
        settings.refinementMode = RefinementMode(
            rawValue: preferences.string(forKey: refinementModeKey) ?? ""
        ) ?? .balanced
        progress.refinementSnapshot = RefinementSnapshot(mode: settings.refinementMode, activeQueue: nil, blocker: nil)
        settings.isRefinementPaused = preferences.bool(forKey: refinementPausedKey)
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

    func startRefinement() {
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
            mode: settings.refinementMode,
            userPaused: settings.isRefinementPaused,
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
    func applyRefinementDisplay(_ snapshot: RefinementSnapshot) {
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
