import AppKit
import Combine
import Foundation
import WaveSearchKit

/// Storage diagnostics and backup/recovery status, published separately from
/// `AppStore` so Settings refreshes do not redraw search or player views.
@MainActor
final class RecoveryState: ObservableObject {
    @Published var status: String?
    @Published var error: String?
    @Published var storageUsage: LibraryStorageUsage?
    @Published var storageError: String?
    @Published var isRefreshingStorage = false
}

extension AppStore {
    var recoveryStatus: String? { recovery.status }
    var recoveryError: String? { recovery.error }
    var storageUsage: LibraryStorageUsage? { recovery.storageUsage }
    var storageError: String? { recovery.storageError }
    var isRefreshingStorage: Bool { recovery.isRefreshingStorage }

    var indexURL: URL { URL(fileURLWithPath: dbPath) }
    var recoveryDirectory: URL { indexURL.deletingLastPathComponent().appendingPathComponent("Recovery", isDirectory: true) }
    var exportDirectory: URL { AudioClipStorage.directory }

    private var backupManifest: LibraryBackupManifest {
        let saved = preferences.data(forKey: saveKey).flatMap { try? JSONDecoder().decode([LibraryFolder].self, from: $0) }
        return .init(folders: ownsBackend ? folders : (saved ?? folders), favourites: favouritePaths.sorted())
    }

    func refreshStorage() {
        guard canUseLibrary, storageTask == nil else { return }
        let index = indexURL, exports = exportDirectory, recoveryDir = recoveryDirectory
        recovery.isRefreshingStorage = true
        storageTask = Task {
            defer { storageTask = nil; recovery.isRefreshingStorage = false }
            let result = await backendWork.run {
                Result { try LibraryRecovery.storage(index: index, exports: exports, recovery: recoveryDir) }
            }
            guard canUseLibrary, let result else { return }
            switch result {
            case .success(let usage): recovery.storageUsage = usage; recovery.storageError = nil
            case .failure(let error): recovery.storageUsage = nil; recovery.storageError = error.localizedDescription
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
            self?.recovery.status = String(localized: "Backup saved to \(url.path).")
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
        let recoveryDir = recoveryDirectory
        let backend = backend
        performRecovery(String(localized: "Restoring backup…"), allowUnopened: true, operation: {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let manifest = try LibraryRecovery.readManifest(at: source)
            if unopened {
                let safety = try LibraryRecovery.recoverUnopened(at: source, index: index, recovery: recoveryDir, previous: previous)
                let saved = try JSONEncoder().encode(manifest.folders)
                let opened = backend.open(index.path, saved)
                let check: Result<String, Error> = opened.opened
                    ? .success(String(localized: "Recovered catalog passed full integrity checks."))
                    : .failure(RecoveryFailure(message: opened.error ?? String(localized: "Recovered catalog could not open. Retry opening the library.")))
                return (opened, manifest.favourites, safety, check)
            }
            try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
            let safety = recoveryDir.appendingPathComponent("Before-Restore-\(UUID().uuidString).wavesearchbackup")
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
            selects.document = SelectsDocument()
            selects.indexedFavouriteIDs = nil
            await AudioAnalysisRepository.shared.clearMemory()
            recovery.status = String(localized: "Restored backup. Previous catalog saved to \(safety.path).")
            if case .failure(let error) = check { recovery.error = error.localizedDescription }
        })
    }

    func checkIntegrity() {
        performRecovery(String(localized: "Checking index integrity…"), operation: { try LibraryRecovery.checkIntegrity() },
                        apply: { [weak self] report in self?.recovery.status = report })
    }

    func clearWaveformCache() {
        performRecovery(String(localized: "Deleting waveform cache…"), operation: {
            guard ws_waveform_cache_clear() == 0 else {
                throw RecoveryFailure(message: ifBackendError() ?? String(localized: "Could not delete waveform cache"))
            }
        }, apply: { [weak self] _ in
            await AudioAnalysisRepository.shared.clearMemory()
            self?.recovery.status = String(localized: "Waveform cache deleted. Waveforms regenerate when previewed or during background refinement. Freed database space will be reused.")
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
            recovery.error = String(localized: "This folder is already connected as another library.")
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
            recovery.status = String(localized: "Reconnected \(folder.name): \(LocalizedText.count(access.folder.fileCount, .sounds)).")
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
        recovery.status = status
        recovery.error = nil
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
                recovery.status = nil
                recovery.error = error.localizedDescription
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
}
