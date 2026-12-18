import AppKit
import Combine
import Foundation
import WaveSearchKit

/// Refinement preferences, library-watch status, and UCS category facets,
/// published separately from `AppStore` so preference or watcher updates do not
/// invalidate the results list or player views.
@MainActor
final class SettingsState: ObservableObject {
    @Published var keepsLibrariesUpdated = true
    @Published var libraryWatchStatus = String(localized: "Waiting for available libraries")
    @Published var isRefinementPaused = false
    @Published var refinementMode: RefinementMode = .balanced
    @Published var categoryFacets: [CategoryFacet] = []
}

extension AppStore {
    var keepsLibrariesUpdated: Bool { settings.keepsLibrariesUpdated }
    var libraryWatchStatus: String { settings.libraryWatchStatus }
    var refinementMode: RefinementMode {
        get { settings.refinementMode }
        set { settings.refinementMode = newValue }
    }
    var isRefinementPaused: Bool {
        get { settings.isRefinementPaused }
        set {
            settings.isRefinementPaused = newValue
            preferences.set(newValue, forKey: refinementPausedKey)
            refinementCoordinator.policyDidChange()
        }
    }
    var categoryFacets: [CategoryFacet] { settings.categoryFacets }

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
        guard settings.refinementMode != mode else { return }
        settings.refinementMode = mode
        preferences.set(mode.rawValue, forKey: refinementModeKey)
        if mode == .fastOnly { _ = ws_cancel_refinement() }
        refinementCoordinator.policyDidChange()
        refinementCoordinator.wake()
    }

    func pauseBackgroundRefinement() {
        guard !isMetadataScanning, settings.refinementMode != .fastOnly else { return }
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

    func setKeepsLibrariesUpdated(_ enabled: Bool) {
        settings.keepsLibrariesUpdated = enabled
        preferences.set(enabled, forKey: "ws_watch_libraries_v1")
        updateLibraryWatching()
    }

    func deferAutomaticScan() {
        guard isMetadataScanning, let id = automaticScanID,
              let folder = folders.first(where: { $0.id == id }) else { return }
        automaticScanDeferred = true
        libraryWatcher.mark([folder.id: automaticScanRescan])
        indexTask?.cancel()
        _ = ws_cancel_indexing()
        progress.indexingPhase = String(localized: "Waiting for foreground work")
        progress.indexingProgress = String(localized: "File changes remain queued until foreground work finishes")
    }

    func updateLibraryWatching() {
        guard watchesLibraries, settings.keepsLibrariesUpdated, canUseLibrary else {
            libraryWatcher.stop()
            settings.libraryWatchStatus = String(localized: "Automatic watching is off. Use Re-index to refresh a library.")
            return
        }
        libraryWatcher.update(folders)
        settings.libraryWatchStatus = libraryWatcher.isWatching
            ? String(localized: "File changes are coalesced and scanned when foreground work is idle. Manual Re-index and Deep Re-index remain available.")
            : folders.contains(where: { !$0.isMissing })
                ? String(localized: "File watching is unavailable. Use Re-index to refresh libraries, or toggle this setting to retry.")
                : String(localized: "Waiting for available libraries")
    }

    func startAvailabilityMonitoring() {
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

    func stopAvailabilityMonitoring() {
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

    func saveFolders() {
        guard let data = try? JSONEncoder().encode(folders) else { return }
        preferences.set(data, forKey: saveKey)
        nextFolderId = (folders.map(\.id).max() ?? 0) + 1
    }
}
