import Foundation
import AVFoundation
import OSLog
import WaveSearchKit

nonisolated struct SearchOutcome: Sendable {
    var files: [SoundFile] = []
    var error: String?
    var cancelled = false
    var needsRefinement = true
    var hasMore = false
    var exampleSourceName: String?
    /// Set on a lexical text stage that still needs semantic refinement.
    var refinementDeadline: ContinuousClock.Instant?
}

/// The semantic stage of a text request, after its lexical results published.
nonisolated struct HybridSearchStage: Sendable {
    let request: SearchRequest
    let deadline: ContinuousClock.Instant
}

/// Immutable request + one atomic C cancellation flag. Every operation and
/// canceller retains this owner, so destroy cannot race either of them.
nonisolated final class SearchRequest: @unchecked Sendable {
    private static let exampleLogger = Logger(subsystem: "SPL.WaveSearch", category: "ExampleSearch")

    enum ExampleSource: Sendable {
        case indexed(Int32)
        case external(URL)
    }

    enum Kind: Sendable {
        case text(String)
        case browse
        case selects(kind: UInt32, name: String, afterID: Int32)
        case browseMore(after: SoundFile)
        case example(ExampleSource)
    }
    let id = UUID()
    let kind: Kind
    let folderID: Int32
    private let handle: OpaquePointer
    private let cancellationLock = NSLock()
    private var cancelled = false

    init?(kind: Kind, folderID: Int32) {
        guard let handle = ws_query_create() else { return nil }
        self.handle = handle
        self.kind = kind
        self.folderID = folderID
    }

    deinit { ws_query_destroy(handle) }
    func cancel() {
        cancellationLock.lock()
        cancelled = true
        cancellationLock.unlock()
        ws_query_cancel(handle)
    }

    func checkCancellation() throws {
        cancellationLock.lock()
        let stopped = cancelled
        cancellationLock.unlock()
        if stopped || Task.isCancelled { throw CancellationError() }
    }

    typealias Backend = @Sendable (SearchRequest, Bool) -> SearchOutcome
    typealias RefinementWait = @Sendable (ContinuousClock.Instant) async throws -> Void

    static func waitForRefinement(until deadline: ContinuousClock.Instant) async throws {
        try await Task.sleep(until: deadline, clock: .continuous)
    }

    func run(lexicalOnly: Bool, backend: @escaping Backend) async -> SearchOutcome {
        let task = Task.detached(priority: .userInitiated) { backend(self, lexicalOnly) }
        return await withTaskCancellationHandler {
            await task.value // Keep the worker slot until the native call really returns.
        } onCancel: {
            self.cancel()
            task.cancel()
        }
    }

    static func execute(_ request: SearchRequest, lexicalOnly: Bool) -> SearchOutcome {
        do { try request.checkCancellation() }
        catch { return SearchOutcome(cancelled: true) }
        if case .example(let source) = request.kind {
            let url: URL
            switch source {
            case .indexed(let id):
                // Follow the committed catalog row, including verified moves.
                var row = WSResult()
                let status = ws_file_lookup_v1(id, &row)
                if status == 0 {
                    return SearchOutcome(error: String(localized: "This sound is no longer in the catalog. Refresh the list and try again."))
                }
                if status == 1 {
                    url = file(row).url
                } else if let full = fullPath(for: id) {
                    url = URL(fileURLWithPath: full)
                } else {
                    exampleLogger.error("Example lookup failed: \(ifBackendError() ?? "Core lookup failed", privacy: .private)")
                    return SearchOutcome(error: String(localized: "Search failed"))
                }
                // Reuse stored fingerprint and/or active embedding without reading source audio.
                var storedRaw = [WSExampleResult](repeating: WSExampleResult(), count: 200)
                for index in storedRaw.indices { storedRaw[index].struct_size = UInt32(MemoryLayout<WSExampleResult>.size) }
                let storedCount = storedRaw.withUnsafeMutableBufferPointer {
                    ws_search_by_example_id_v1(request.handle, id, request.folderID, $0.baseAddress, Int32($0.count))
                }
                if storedCount == WS_QUERY_CANCELLED { return SearchOutcome(cancelled: true) }
                if storedCount >= 0 {
                    return SearchOutcome(files: storedRaw.prefix(Int(storedCount)).map { file($0.result, group: $0.acoustic_group_id) },
                                         exampleSourceName: url.deletingPathExtension().lastPathComponent)
                }
                guard storedCount == WS_EXAMPLE_NOT_ANALYZED else {
                    return exampleFailure(url, diagnostic: ifBackendError() ?? "Core status \(storedCount)")
                }
            case .external(let externalURL):
                url = externalURL
            }
            // Retain the original chooser/drop URL and its permission through
            // decoding AND the native call. Worker draining precedes core close.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                // A dropped directory or named pipe is also a file URL. Reject
                // these off-main before a decoder can open a blocking stream.
                guard url.isFileURL,
                      try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ExampleAudio.DecodeError.unsupported
                }
                try request.checkCancellation()
                var raw = [WSExampleResult](repeating: WSExampleResult(), count: 200)
                for index in raw.indices { raw[index].struct_size = UInt32(MemoryLayout<WSExampleResult>.size) }
                let count: Int32
                if url.path.withCString({ ws_core_decodes_path($0) }) != 0 {
                    count = url.path.withCString { path in
                        raw.withUnsafeMutableBufferPointer {
                            ws_search_by_example_v2(request.handle, path, request.folderID, $0.baseAddress, Int32($0.count))
                        }
                    }
                } else {
                    let pcm = try ExampleAudio.decode(url, checkCancellation: request.checkCancellation)
                    try request.checkCancellation()
                    count = pcm.samples.withUnsafeBufferPointer { samples in
                        raw.withUnsafeMutableBufferPointer {
                            ws_search_by_example_pcm_v2(request.handle, samples.baseAddress, UInt64(pcm.frames),
                                                       pcm.channels, pcm.sampleRate, request.folderID,
                                                       $0.baseAddress, Int32($0.count))
                        }
                    }
                }
                if count == WS_QUERY_CANCELLED { return SearchOutcome(cancelled: true) }
                guard count >= 0 else { return exampleFailure(url, diagnostic: ifBackendError() ?? "Core status \(count)") }
                return SearchOutcome(files: raw.prefix(Int(count)).map { file($0.result, group: $0.acoustic_group_id) },
                                     exampleSourceName: url.deletingPathExtension().lastPathComponent)
            } catch is CancellationError {
                return SearchOutcome(cancelled: true)
            } catch let error as ExampleAudio.DecodeError {
                return SearchOutcome(error: String(localized: "Cannot use \(url.lastPathComponent): \(error.localizedDescription)"))
            } catch {
                return exampleFailure(url, diagnostic: String(describing: error))
            }
        }
        let browsing: Bool
        switch request.kind { case .browse, .browseMore, .selects: browsing = true; default: browsing = false }
        let pageSize = 200
        let capacity = browsing ? pageSize + 1 : 500
        var raw = [WSResult](repeating: WSResult(), count: capacity)
        let count = raw.withUnsafeMutableBufferPointer { buffer -> Int32 in
            switch request.kind {
            case .text(let text):
                return text.withCString {
                    ws_search_v2(request.handle, $0, request.folderID, buffer.baseAddress, Int32(buffer.count),
                                 lexicalOnly ? UInt32(WS_SEARCH_LEXICAL_ONLY) : UInt32(WS_SEARCH_HYBRID))
                }
            case .selects(let kind, let name, let afterID):
                return name.withCString {
                    ws_selects_list_v1(request.handle, kind, $0, request.folderID, afterID, buffer.baseAddress, Int32(buffer.count))
                }
            case .browse:
                return ws_list_folder_page_v2(request.handle, request.folderID, nil, 0, buffer.baseAddress, Int32(buffer.count))
            case .browseMore(let after):
                return after.name.withCString {
                    ws_list_folder_page_v2(request.handle, request.folderID, $0, Int32(after.id), buffer.baseAddress, Int32(buffer.count))
                }
            case .example: preconditionFailure("Handled above")
            }
        }
        guard count >= 0 else { return failure(count) }
        let needsRefinement: Bool
        if case .text(let text) = request.kind {
            needsRefinement = lexicalOnly && text.withCString { ws_search_needs_refinement($0) != 0 }
        } else {
            needsRefinement = false
        }
        return SearchOutcome(files: raw.prefix(browsing ? min(Int(count), pageSize) : Int(count)).map { file($0) },
                             needsRefinement: needsRefinement, hasMore: browsing && count > pageSize)
    }

    private static func failure(_ code: Int32) -> SearchOutcome {
        // This function runs on the same thread as the failing C call.
        SearchOutcome(error: ifBackendError() ?? String(localized: "Search failed"), cancelled: code == WS_QUERY_CANCELLED)
    }

    private static func exampleFailure(_ url: URL, diagnostic: String) -> SearchOutcome {
        exampleLogger.error("Example search failed: \(diagnostic, privacy: .private)")
        return SearchOutcome(error: String(localized: "Could not use \(url.lastPathComponent) as a search example. Make sure it opens or choose another audio file."))
    }

    static func fullPath(for fileID: Int32) -> String? {
        var required: UInt64 = 0
        guard ws_file_path_v1(fileID, nil, 0, &required) == -2,
              required > 1, required <= 64 * 1024 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(required))
        let copied = buffer.withUnsafeMutableBufferPointer {
            ws_file_path_v1(fileID, $0.baseAddress, required, &required)
        }
        guard copied == 1 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func file(_ result: WSResult, group: Int64 = 0) -> SoundFile {
        var path = withUnsafeBytes(of: result.path) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        if path.utf8.count >= MemoryLayout.size(ofValue: result.path) - 1,
           let full = fullPath(for: result.file_id) {
            path = full
        }
        return SoundFile(
            id: Int(result.file_id), folderId: Int(result.folder_id),
            path: path,
            name: withUnsafeBytes(of: result.name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) },
            durationMs: Int(result.duration_ms), contentHash: result.content_hash, acousticGroupId: group
        )
    }
}
