import Foundation
import WaveSearchKit

/// Decodes a NUL-terminated fixed-size C char array imported as a Swift tuple.
nonisolated func cString<T>(from tuple: T) -> String {
    withUnsafeBytes(of: tuple) {
        String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
    }
}

/// Decodes a fixed-size C path buffer and fetches the full path via
/// `ws_file_path_v1` if the buffer may have been truncated.
nonisolated func resolveFilePath<T>(from tuple: T, fileID: Int32) -> String {
    let fixed = cString(from: tuple)
    if fixed.utf8.count >= MemoryLayout<T>.size - 1,
       let full = SearchRequest.fullPath(for: fileID) {
        return full
    }
    return fixed
}

nonisolated struct LibraryFolder: Identifiable, Codable, Sendable {
    let id: Int
    var name: String
    var path: String
    var fileCount: Int = 0
    var bookmark: Data?
    var volumeUUID: String?
    /// Whether tags and collections are shared through the folder itself.
    var sharesTags: Bool?
    // Availability is a runtime observation, never a filesystem operation in a view.
    var isMissing = true
    /// What the last scan could not read; kept in memory only, like the core's list.
    var skipped = SkippedFiles()

    private enum CodingKeys: String, CodingKey {
        case id, name, path, fileCount, bookmark, volumeUUID, sharesTags
    }
}

/// Files and folders a scan skipped because they could not be read.
nonisolated struct SkippedFiles: Equatable, Sendable {
    struct Item: Hashable, Sendable {
        enum Reason: Sendable {
            case permission, busy, unreadable

            init(_ code: UInt32) {
                switch code {
                case WS_SCAN_ISSUE_PERMISSION: self = .permission
                case WS_SCAN_ISSUE_BUSY: self = .busy
                default: self = .unreadable
                }
            }

            var title: String {
                switch self {
                case .permission: String(localized: "No permission to read it")
                case .busy: String(localized: "In use by another app")
                case .unreadable: String(localized: "Disk or name error")
                }
            }
        }
        let path: String
        let isDirectory: Bool
        let reason: Reason
    }
    var items: [Item] = []
    var total = 0 // The core lists the first 256.

    static func last(folderID: Int32) -> SkippedFiles {
        var skipped = SkippedFiles()
        var raw = WSScanIssue()
        raw.struct_size = UInt32(MemoryLayout<WSScanIssue>.size)
        while ws_scan_issue_v1(folderID, UInt32(skipped.items.count), &raw) == 1 {
            skipped.items.append(.init(path: cString(from: raw.path), isDirectory: raw.is_directory != 0, reason: .init(raw.reason)))
            skipped.total = Int(raw.total)
        }
        return skipped
    }
}

nonisolated struct LibraryOpenResult: Sendable {
    var opened: Bool
    var folders: [LibraryFolder] = []
    var scopes: [Int: URL] = [:]
    var error: String?
}

nonisolated struct LibraryAccess: Sendable {
    var folder: LibraryFolder
    var scope: URL?
}

nonisolated struct LibraryAvailability: Sendable {
    let id: Int
    let path: String
    let isMissing: Bool
}

nonisolated struct LibraryScanResult: Sendable {
    var result: Int32
    var count: Int32
    var error: String?
    var favouriteMoves: [String: String] = [:]
    var selectedFile: SoundFile?
    var skipped = SkippedFiles()
}

/// Blocking host/core boundary. Call these operations on a worker, not MainActor.
/// Injectable to exercise lifecycle ordering without touching a user's database.
nonisolated struct LibraryBackend: Sendable {
    var open: @Sendable (String, Data?) -> LibraryOpenResult
    var remove: @Sendable (Int32) -> String?
    var authorize: @Sendable (LibraryFolder) -> LibraryAccess
    var availability: @Sendable ([LibraryFolder]) -> [LibraryAvailability]
    var releaseScope: @Sendable (URL) -> Void
    var close: @Sendable () -> Void
    var scan: @Sendable (Int32, String, Bool, LibraryRescan, [String], Int?) -> LibraryScanResult = {
        scanLive(id: $0, path: $1, deep: $2, rescan: $3, favourites: $4, selectedID: $5)
    }

    /// Parallel inspection helps SSDs and hurts hard drives, which seek between
    /// the concurrent reads. An Apple silicon Mac's internal storage is always
    /// solid state; external, network and Intel internal volumes stay serial.
    private static func servesParallelReads(_ path: String) -> Bool {
        #if arch(arm64)
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey])
        return values?.volumeIsInternal == true && values?.volumeIsLocal == true
        #else
        return false
        #endif
    }

    private static func scanLive(id: Int32, path: String, deep: Bool, rescan: LibraryRescan, favourites: [String], selectedID: Int?) -> LibraryScanResult {
        var references: [String: Int32] = [:]
        let prefix = path.hasSuffix("/") ? path : path + "/"
        for favourite in favourites where favourite.hasPrefix(prefix) {
            var row = WSResult()
            if favourite.withCString({ ws_file_lookup_path_v1($0, &row) }) == 1, row.folder_id == id {
                references[favourite] = row.file_id
            }
        }
        var flags = deep ? UInt32(WS_INDEX_DEEP) : UInt32(WS_INDEX_FAST)
        if servesParallelReads(path) { flags |= UInt32(WS_INDEX_PARALLEL) }
        guard !Task.isCancelled else { return .init(result: -1, count: 0, error: "Cancelled") }
        let code: Int32
        if case .subtrees(let subtrees) = rescan, !deep {
            // Duplicated C strings stay valid for the synchronous call.
            let directories = subtrees.sorted().map { strdup($0) }
            defer { directories.forEach { free($0) } }
            let pointers = directories.map { UnsafePointer($0) }
            code = path.withCString { root in
                pointers.withUnsafeBufferPointer {
                    ws_index_subtrees_v1(id, root, $0.baseAddress, UInt32($0.count), flags)
                }
            }
        } else {
            code = path.withCString { ws_index_folder_ex(id, $0, flags) }
        }
        let error = code < 0 ? ifBackendError() : nil
        let count = ws_folder_count(id)
        var result = LibraryScanResult(result: code, count: count, error: error ?? (count < 0 ? ifBackendError() : nil))
        guard code == 0, count >= 0 else { return result }
        result.skipped = SkippedFiles.last(folderID: id)
        for (oldPath, fileID) in references {
            var row = WSResult()
            let lookup = ws_file_lookup_v1(fileID, &row)
            if lookup == 1, row.folder_id == id {
                let current = SearchRequest.file(row)
                if current.path != oldPath { result.favouriteMoves[oldPath] = current.path }
            } else if lookup < 0, let currentPath = SearchRequest.fullPath(for: fileID),
                      currentPath != oldPath {
                result.favouriteMoves[oldPath] = currentPath
            }
        }
        if let selectedID {
            var row = WSResult()
            if ws_file_lookup_v1(Int32(selectedID), &row) == 1, row.folder_id == id {
                result.selectedFile = SearchRequest.file(row)
            }
        }
        return result
    }

    private final class LiveEngineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handle: OpaquePointer?

        func open(_ path: String) -> Int32 {
            guard ws_abi_version() == WS_ABI_VERSION else { return -1 }
            lock.lock()
            defer { lock.unlock() }
            if handle == nil { handle = ws_engine_create_v1() }
            guard let engine = handle else { return -1 }
            return path.withCString { ws_engine_open_v1(engine, $0) }
        }

        func close() {
            lock.lock()
            let engine = handle
            handle = nil
            lock.unlock()
            if let engine { ws_engine_destroy_v1(engine) }
        }
    }

    private static let liveEngine = LiveEngineBox()

    static let live = LibraryBackend(
        open: { path, savedData in
            do {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                return .init(opened: false, error: error.localizedDescription)
            }
            guard liveEngine.open(path) == 0 else {
                return .init(opened: false, error: ifBackendError() ?? String(localized: "Database initialization failed"))
            }
            let saved = savedData.flatMap { try? JSONDecoder().decode([LibraryFolder].self, from: $0) } ?? []
            var result = LibraryOpenResult(opened: true)
            for folder in saved {
                var access = resolveAccess(folder)
                let count = ws_folder_count(Int32(folder.id))
                if count < 0 { result.error = ifBackendError() ?? String(localized: "Failed to read library count") }
                access.folder.fileCount = max(0, Int(count))
                result.folders.append(access.folder)
                if let scope = access.scope { result.scopes[folder.id] = scope }
            }
            return result
        },
        remove: { id in
            ws_remove_folder(id) == 0 ? nil : (ifBackendError() ?? String(localized: "Failed to remove indexed folder"))
        },
        authorize: { resolveAccess($0) },
        availability: { folders in
            folders.map { folder in
                let volume = volumeUUID(at: folder.path)
                return .init(id: folder.id, path: folder.path,
                             isMissing: !FileManager.default.fileExists(atPath: folder.path)
                                || (folder.volumeUUID.map { $0 != volume } ?? false))
            }
        },
        releaseScope: { $0.stopAccessingSecurityScopedResource() },
        close: { liveEngine.close() }
    )

    private static func resolveAccess(_ original: LibraryFolder) -> LibraryAccess {
        var folder = original
        var url = URL(fileURLWithPath: folder.path)
        var stale = false
        if let bookmark = folder.bookmark,
           let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                   relativeTo: nil, bookmarkDataIsStale: &stale) {
            url = resolved
        }
        let scoped = url.startAccessingSecurityScopedResource()
        if folder.bookmark == nil || stale {
            folder.bookmark = try? url.bookmarkData(options: .withSecurityScope,
                                                   includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        // Do not silently change catalog paths when a bookmark resolves elsewhere.
        let volume = volumeUUID(at: folder.path)
        if folder.volumeUUID == nil { folder.volumeUUID = volume }
        folder.isMissing = !FileManager.default.fileExists(atPath: folder.path)
            || (folder.volumeUUID.map { $0 != volume } ?? false)
        return .init(folder: folder, scope: scoped ? url : nil)
    }

    private static func volumeUUID(at path: String) -> String? {
        try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }
}
