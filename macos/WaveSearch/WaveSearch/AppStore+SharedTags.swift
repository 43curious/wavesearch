import Foundation
import WaveSearchKit

/// Tags and collections shared through a library's own folder.
extension AppStore {
    static let sharedTagsInterval = Duration.seconds(60)

    func setSharesTags(_ shares: Bool, in folder: LibraryFolder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[index].sharesTags = shares
        saveFolders()
        if shares { syncSharedTags() }
    }

    /// Other people's changes arrive only when something looks for them.
    func startSharedTagsMonitoring() {
        sharedTagsTimer?.cancel()
        sharedTagsTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.sharedTagsInterval)
                guard !Task.isCancelled else { return }
                self?.syncSharedTags()
            }
        }
    }

    /// A finished scan asks again, so a running one is left alone.
    func syncSharedTags() {
        guard canUseLibrary, !isMetadataScanning else { return }
        guard sharedTagsTask == nil else { sharedTagsAgain = true; return }
        let shared = folders.filter { $0.sharesTags == true && !$0.isMissing }
        guard !shared.isEmpty else { return }
        let scopes = activeScopes
        sharedTagsTask = Task {
            let outcome = await backendWork.run(priority: .utility) {
                var received = false
                var problem: String?
                for folder in shared {
                    let scope = scopes[folder.id]
                    let scoped = scope?.startAccessingSecurityScopedResource() ?? false
                    defer { if scoped { scope?.stopAccessingSecurityScopedResource() } }
                    var report = WSSharedTagsReport()
                    report.struct_size = UInt32(MemoryLayout<WSSharedTagsReport>.size)
                    if ws_shared_tags_sync_v1(Int32(folder.id), folder.path, &report) == 0 {
                        received = received || report.received > 0
                    } else {
                        // Changes may have arrived even when this member's own could not be written.
                        received = true
                        problem = problem ?? Self.sharedTagsProblem(ifBackendError() ?? "", in: folder.name)
                    }
                }
                return (received: received, problem: problem)
            }
            sharedTagsTask = nil
            guard let outcome, canUseLibrary else { return }
            if outcome.received {
                await refreshSelects()
                if selectsFilter != nil { refreshSearch() }
            }
            if let problem = outcome.problem, lastBackendError != problem { lastBackendError = problem }
            if sharedTagsAgain {
                sharedTagsAgain = false
                syncSharedTags()
            }
        }
    }

    private nonisolated static func sharedTagsProblem(_ reason: String, in library: String) -> String {
        switch reason {
        case "UnsupportedSharedTags":
            String(localized: "Someone shares tags in \(library) from a newer WaveSearch. Update to keep receiving them.")
        case "AccessDenied", "PermissionDenied", "ReadOnlyFileSystem":
            String(localized: "WaveSearch cannot write in \(library), so its tags are not shared.")
        default:
            String(localized: "The tags in \(library) are not shared: \(reason)")
        }
    }
}
