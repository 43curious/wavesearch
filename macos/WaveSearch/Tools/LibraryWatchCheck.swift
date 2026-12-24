import Foundation
import Darwin
import os
import WaveSearchKit

@MainActor
private final class EventSource {
    var receive: (@Sendable (LibraryWatchEvent) -> Void)?
    var starts: [[String]] = []
    var stops = 0

    var source: LibraryWatchSource {
        LibraryWatchSource { [self] paths, receive in
            starts.append(paths)
            self.receive = receive
            return { self.stops += 1 }
        }
    }
}

nonisolated private final class BlockingScan: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var entries: [String] = []
    var events: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    func record(_ event: String) { lock.lock(); entries.append(event); lock.unlock() }
    func run() {
        precondition(!Thread.isMainThread)
        record("scan-start")
        gate.wait() // Deliberately ignores Task cancellation; shutdown must drain it.
        record("scan-end")
    }
    func release() { gate.signal() }
}

nonisolated private final class MetadataInspections: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func inspect(_ path: String) -> AudioFileMetadata {
        lock.lock(); count += 1; lock.unlock()
        return AudioFileMetadata.inspect(path: path)
    }
}

struct LibraryWatchCheck {
    @MainActor static func main() async throws {
        if CommandLine.arguments.contains("--native") {
            try await nativeEvents()
            return
        }
        try await Task.detached { try selectsDocumentFiles() }.value
        await coalescingAndRecovery()
        await rescanScopes()
        await retryDoesNotBlockOtherRoots()
        try await favouriteRelocation()
        await shutdownDrainsScanning()
        await deferredScanKeepsStatusVisible()
        print("PASS: library event coalescing/recovery, real file relocation and watcher shutdown")
    }

    private static func until(_ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        precondition(predicate(), "Library watch check timed out")
    }

    nonisolated private static func selectsDocumentFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-selects-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = root.appendingPathComponent("Selección 雨.json")
        let contents = Data(#"{"version":1,"sources":[]}"#.utf8)
        try contents.write(to: document)
        let linked = root.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: document)
        for url in [document, linked] {
            let read = try PortableSelects.readImport(url)
            precondition(read == contents, "Regular selects documents and symlinks must retain their bytes")
            let decoded = try JSONDecoder().decode(SelectsDocument.self, from: read)
            precondition(decoded.sources.isEmpty)
        }
        let pipe = root.appendingPathComponent("pipe.json")
        precondition(pipe.path.withCString { mkfifo($0, 0o600) } == 0)
        let linkedPipe = root.appendingPathComponent("linked-pipe.json")
        try FileManager.default.createSymbolicLink(at: linkedPipe, withDestinationURL: pipe)
        for url in [pipe, linkedPipe, root, URL(fileURLWithPath: "/dev/null")] {
            let rejected = OSAllocatedUnfairLock(initialState: false)
            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { completed.signal() }
                do {
                    _ = try PortableSelects.readImport(url)
                } catch PortableSelects.ImportError.notRegularFile {
                    rejected.withLock { $0 = true }
                } catch {}
            }
            // A blocking FIFO open must fail this test rather than hang the suite.
            precondition(completed.wait(timeout: .now() + 5) == .success, "Non-regular selects import blocked")
            precondition(rejected.withLock { $0 }, "A non-regular document must be rejected before reading")
        }
        // Exercise the exact byte ceiling, then reject one extra byte. Padding
        // retains a valid JSON document and avoids a large fixture in the repo.
        do {
            let output = try FileHandle(forWritingTo: document)
            defer { try? output.close() }
            try output.seekToEnd()
            let padding = Data(repeating: 0x20, count: 64 * 1024)
            var remaining = PortableSelects.limit - contents.count
            while remaining > 0 {
                let count = min(remaining, padding.count)
                try output.write(contentsOf: padding.prefix(count))
                remaining -= count
            }
        }
        let atLimit = try PortableSelects.readImport(linked)
        precondition(atLimit.count == PortableSelects.limit && atLimit.starts(with: contents))
        do {
            let output = try FileHandle(forWritingTo: document)
            defer { try? output.close() }
            try output.truncate(atOffset: UInt64(PortableSelects.limit + 1))
        }
        do {
            _ = try PortableSelects.readImport(document)
            preconditionFailure("Oversized selects document accepted")
        } catch let error as CocoaError {
            precondition(error.code == .fileReadTooLarge)
        }
        print("PASS: selects JSON regular files, Unicode/symlinks, nonblocking FIFO/device/directory rejection and 16 MiB boundary")
    }

    private static func coalescingAndRecovery() async {
        let source = EventSource()
        var calls: [Int] = []
        var busy = false
        let coordinator = LibraryWatchCoordinator(source: source.source, delay: .milliseconds(5)) { id, _ in
            guard !busy else { return false }
            calls.append(id)
            return true
        }
        let first = LibraryFolder(id: 1, name: "One", path: "/one", isMissing: false)
        var second = LibraryFolder(id: 2, name: "Two", path: "/two", isMissing: false)
        coordinator.update([first, second])
        await until { calls.count == 2 }
        precondition(calls == [1, 2], "Starting at now must reconcile downtime for each library")
        for _ in 0..<500 { source.receive?(.init(paths: ["/one/nested/clip.wav"])) }
        await until { calls.count == 3 }
        try? await Task.sleep(for: .milliseconds(30))
        precondition(calls == [1, 2, 1], "An event burst must produce one pending root, not hundreds of scans")
        busy = true
        source.receive?(.init(paths: ["/two/clip.wav"]))
        try? await Task.sleep(for: .milliseconds(30))
        precondition(calls.count == 3, "Foreground work must defer reconciliation")
        busy = false
        coordinator.wake()
        await until { calls.count == 4 }
        precondition(calls.last == 2)
        source.receive?(.init(requiresFullScan: true))
        await until { calls.count == 6 }
        precondition(Array(calls.suffix(2)) == [1, 2], "Lost events must reconcile every root fairly")
        let obsolete = source.receive
        second.path = "/reconnected"
        coordinator.update([second])
        await until { calls.count == 7 }
        precondition(source.stops == 1 && source.starts.last == ["/reconnected"])
        coordinator.stop()
        obsolete?(.init(requiresFullScan: true))
        source.receive?(.init(paths: ["/reconnected/new.wav"]))
        try? await Task.sleep(for: .milliseconds(30))
        precondition(calls.count == 7 && source.stops == 2, "Stopped/replaced sources must not admit new scans")
        print("PASS: 500-event burst, busy admission, downtime/loss, fair roots, reconnect and obsolete callbacks")
    }

    private static func rescanScopes() async {
        let source = EventSource()
        var calls: [LibraryRescan] = []
        var busy = false
        let coordinator = LibraryWatchCoordinator(source: source.source, delay: .milliseconds(5)) { _, rescan in
            guard !busy else { return false }
            calls.append(rescan)
            return true
        }
        defer { coordinator.stop() }
        coordinator.update([LibraryFolder(id: 1, name: "Lib", path: "/lib", isMissing: false)])
        await until { calls.count == 1 }
        precondition(calls == [.full], "Startup must reconcile the whole root")
        source.receive?(.init(paths: ["/lib/a/b/x.wav", "/lib/a/b/y.wav", "/lib/c/z.wav"]))
        await until { calls.count == 2 }
        precondition(calls.last == .subtrees(["a/b", "c"]), "File events must rescan only their directories")
        // A directory item rescans itself: a new top-level pack, a removed or
        // renamed folder (whose old and new names both arrive as events).
        source.receive?(.init(paths: ["/lib/Pack", "/lib/a/old"], directories: ["/lib/Pack", "/lib/a/old"]))
        await until { calls.count == 3 }
        precondition(calls.last == .subtrees(["Pack", "a/old"]))
        source.receive?(.init(paths: ["/lib/root.wav"]))
        await until { calls.count == 4 }
        precondition(calls.last == .full, "A root-level file has no directory below the root")
        source.receive?(.init(paths: (0...LibraryRescan.maxSubtrees).map { "/lib/d\($0)/x.wav" }))
        await until { calls.count == 5 }
        precondition(calls.last == .full, "Too many directories must become one complete walk")
        // Deferred hints merge without losing scope; any full request wins.
        busy = true
        source.receive?(.init(paths: ["/lib/a/x.wav"]))
        coordinator.mark([1: .subtrees(["b"])])
        try? await Task.sleep(for: .milliseconds(30))
        busy = false
        coordinator.wake()
        await until { calls.count == 6 }
        precondition(calls.last == .subtrees(["a", "b"]))
        busy = true
        source.receive?(.init(paths: ["/lib/a/x.wav"]))
        coordinator.requestFullReconciliation()
        try? await Task.sleep(for: .milliseconds(30))
        busy = false
        coordinator.wake()
        await until { calls.count == 7 }
        precondition(calls.last == .full)
        precondition(LibraryRescan.containing("/lib/./x.wav", root: "/lib") == .full)
        precondition(LibraryRescan.containing("/library/x.wav", root: "/lib") == nil)
        print("PASS: subtree hints, directory items, root-level/overflow escalation and merged deferral")
    }

    private static func retryDoesNotBlockOtherRoots() async {
        let source = EventSource()
        var calls: [Int] = []
        let coordinator = LibraryWatchCoordinator(source: source.source, delay: .milliseconds(5)) { id, _ in
            calls.append(id)
            return true
        }
        defer { coordinator.stop() }
        coordinator.update([
            LibraryFolder(id: 1, name: "Failed", path: "/failed", isMissing: false),
            LibraryFolder(id: 2, name: "Healthy", path: "/healthy", isMissing: false),
        ])
        await until { calls.count == 2 }
        coordinator.retry(1) // Leave a real 30-second backoff timer pending.
        source.receive?(.init(paths: ["/healthy/first.wav"]))
        await until { calls.count == 3 }
        precondition(calls == [1, 2, 2], "Healthy changes must preempt another root's backoff without retrying it early")
        // Serving the healthy root restores the delayed timer; another event
        // must be able to preempt it again without losing the dirty retry root.
        source.receive?(.init(paths: ["/healthy/second.wav"]))
        await until { calls.count == 4 }
        precondition(calls == [1, 2, 2, 2])
        print("PASS: healthy library changes preempt another root's retry timer while preserving its backoff")
    }

    private static func favouriteRelocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-move-check-\(UUID().uuidString)")
        let sounds = root.appendingPathComponent("sounds")
        try FileManager.default.createDirectory(at: sounds, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // One second of silent PCM16, 8 kHz. No user sources or audio device.
        var bytes = Data([82,73,70,70,164,62,0,0,87,65,86,69,102,109,116,32,
                          16,0,0,0,1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0,
                          100,97,116,97,128,62,0,0])
        bytes.append(Data(repeating: 0, count: 16000))
        let old = sounds.appendingPathComponent("AIRBlow_old.wav")
        let new = sounds.appendingPathComponent("AIRBlow_new.wav")
        try bytes.write(to: old)
        let wrongVolume = LibraryFolder(id: 99, name: "Wrong volume", path: sounds.path,
                                        volumeUUID: "another-volume", isMissing: false)
        let observation = await Task.detached { LibraryBackend.live.availability([wrongVolume]) }.value
        precondition(observation.first?.isMissing == true,
                     "An existing mountpoint on another volume must not become an empty authoritative library")
        let suite = "wavesearch-moves-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        var backend = LibraryBackend.live
        backend.authorize = { folder in
            var available = folder
            available.isMissing = false
            return .init(folder: available)
        }
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        let store = AppStore(storageDirectory: root, backend: backend, preferences: preferences,
                             startsRefinement: false, watchesLibraries: false)
        store.bootstrap()
        await store.waitUntilStarted()
        precondition(store.isReady)
        store.addFolder(at: sounds)
        await store.waitForLibraryChange()
        await store.waitForIndexing()
        store.selectedFolderId = store.folders[0].id
        store.search("")
        await store.waitForSearch()
        await store.refreshCategories()
        precondition(store.categoryFacets.count == 1 && store.categoryFacets[0].id == "AIRBlow" && store.categoryFacets[0].count == 1)
        store.searchCategory("AIRBlow")
        await store.waitForSearch()
        precondition(store.results.count == 1 && store.query == "cat:AIRBlow")
        let file = store.results.first!
        store.toggleFavourite(file)
        await store.waitForSelects()
        store.editSelects(file: file, kind: UInt32(WS_SELECTS_TAG), name: "雨 café")
        await store.waitForSelects()
        let membership = SelectsMembership(name: "Proyecto 東京", start_ms: 100, end_ms: 500)
        store.editSelects(file: file, kind: UInt32(WS_SELECTS_COLLECTION), name: membership.name, range: membership)
        await store.waitForSelects()
        let portable = root.appendingPathComponent("Selección 雨.json")
        let summary = try await Task.detached {
            try PortableSelects.writeExport(portable)
            return try PortableSelects.importData(PortableSelects.readImport(portable))
        }.value
        precondition(summary.contains("merged 1") && summary.contains("unresolved 0"))
        store.browseSelects(kind: UInt32(WS_SELECTS_TAG), name: "雨 café")
        await store.waitForSearch()
        precondition(store.results.map(\.id) == [file.id], "Tag browsing must use catalog queries")
        let player = PlayerController.shared
        player.seek(to: 0.3)
        player.setSelection(0.2...0.8)
        try FileManager.default.moveItem(at: old, to: new)
        store.indexFolder(store.folders[0])
        await store.waitForIndexing()
        await store.waitForSearch()
        precondition(store.selectedFile?.id == file.id && store.selectedFile?.path == new.path)
        precondition(store.favouritePaths == [new.path], "Favourite paths must follow verified IDs")
        precondition(player.currentFile?.path == new.path && player.selection == 0.2...0.8 && player.progress == 0.3,
                     "The selected sound must keep its playhead/range when reopening its moved URL")
        precondition(preferences.stringArray(forKey: "ws_favourites_v1") == [new.path])

        var fields = try await Task.detached { [path = new.path] in try DescriptiveMetadata.read(path) }.value
        precondition(fields == DescriptiveMetadata() && UCSCategory.all.count == 753)
        fields.description = " Puerta 雨 "
        fields.fxName = "Slam"
        let changes = try fields.changes(from: DescriptiveMetadata())
        precondition(changes == ["description": "Puerta 雨", "fxName": "Slam"], "Only edited fields are written")
        precondition(fields.ucsName(for: new.path) == "AIRBlow_Slam_NONE_NONE")
        let failure = await store.editMetadata([store.selectedFile!], changes: changes, renamesToUCS: true)
        await store.waitForSearch()
        let edited = sounds.appendingPathComponent("AIRBlow_Slam_NONE_NONE.wav")
        precondition(failure == nil && store.selectedFile?.id == file.id && store.selectedFile?.path == edited.path)
        precondition(store.favouritePaths == [edited.path] && player.currentFile?.path == edited.path && player.selection == 0.2...0.8,
                     "Favourites and the player follow a file WaveSearch renames")
        let written = try Data(contentsOf: edited)
        precondition(written.range(of: bytes.dropFirst(12)) != nil, "Metadata edits keep the audio")
        let refusal = await store.editMetadata([store.selectedFile!], changes: ["catId": "nope"], renamesToUCS: false)
        precondition(refusal?.isEmpty == false, "A refused edit is reported")
        try FileManager.default.moveItem(at: edited, to: new)
        store.indexFolder(store.folders[0])
        await store.waitForIndexing()
        await store.waitForSearch()
        await store.refreshSelects()
        precondition(store.selectsDocument.sources.count == 1)

        let shared = sounds.appendingPathComponent(".wavesearch/tags")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let teammate = shared.appendingPathComponent("teammate.json")
        try Data(#"{"version":1,"entries":[{"path":"AIRBlow_new.wav","kind":1,"name":"equipo","changed_ms":5,"present":true}]}"#.utf8).write(to: teammate)
        store.setSharesTags(true, in: store.folders[0])
        await store.sharedTagsTask?.value
        precondition(store.selectsDocument.sources[0].tags == ["equipo", "雨 café"], "A teammate's tag arrives through the library folder")
        try Data(#"{"version":1,"entries":[{"path":"AIRBlow_new.wav","kind":1,"name":"equipo","changed_ms":6,"present":false}]}"#.utf8).write(to: teammate)
        store.syncSharedTags()
        await store.sharedTagsTask?.value
        precondition(store.selectsDocument.sources[0].tags == ["雨 café"], "A teammate's removal arrives")
        let own = try FileManager.default.contentsOfDirectory(at: shared, includingPropertiesForKeys: nil).first { $0 != teammate && $0.lastPathComponent != "teammate.json" }
        let offers = try own.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self).contains("雨 café") }
        precondition(offers == true, "Local tags are offered")
        precondition(LibraryRescan.containing(sounds.path + "/.wavesearch/tags/x.json", root: sounds.path) == nil)
        store.setSharesTags(false, in: store.folders[0])
        print("PASS: tags shared through the library folder")
        let saved = store.selectsDocument.sources[0]
        precondition(saved.path == new.path && saved.favourite && saved.tags == ["雨 café"] && saved.collections == [membership],
                     "Verified moves must retain catalog annotations and saved ranges")
        store.renameSelects(kind: UInt32(WS_SELECTS_TAG), from: "雨 café", to: "Rain 東京")
        await store.waitForSelects()
        await store.waitForSearch()
        precondition(store.selectsFilter?.name == "Rain 東京" && store.results.map(\.id) == [file.id],
                     "Active tag browsing must follow a committed rename")
        store.renameSelects(kind: UInt32(WS_SELECTS_COLLECTION), from: membership.name, to: "Edit café")
        await store.waitForSelects()
        let renamed = store.selectsDocument.sources[0]
        precondition(renamed.tags == ["Rain 東京"] && renamed.favourite)
        precondition(renamed.collections == [SelectsMembership(name: "Edit café", start_ms: 100, end_ms: 500)],
                     "Renaming a collection must retain saved ranges")
        let savedRange = renamed.collections[0]
        precondition(savedRange.previewRange(duration: 0.2) == 0.5...1,
                     "The overlapping part of a saved range must remain available")
        precondition(savedRange.previewRange(duration: 0.1) == nil && savedRange.previewRange(duration: 0.08) == nil,
                     "A range ending up outside the source must not turn into whole-file playback")
        store.browseSelects(kind: UInt32(WS_SELECTS_COLLECTION), name: "Edit café")
        await store.waitForSearch()
        precondition(store.results.map(\.id) == [file.id])
        print("PASS: tag and collection renames preserve ranges and retarget active browsing")
        let inspections = MetadataInspections()
        let metadata = AudioMetadataStore(inspect: { inspections.inspect($0) })
        let movedFile = store.selectedFile!
        metadata.load(movedFile)
        await until { metadata.metadata(for: movedFile) != nil }
        precondition(metadata.metadata(for: movedFile)?.sampleRate == 8000 && inspections.calls == 0,
                     "Indexed technical metadata must avoid an AVAudioFile inspection")
        // Change source headers while the catalog still describes 8 kHz. Its
        // cached metadata must be rejected before a new snapshot is published.
        bytes[24] = 128; bytes[25] = 62
        bytes[28] = 0; bytes[29] = 125
        try bytes.write(to: new)
        // A row that disappears before its inspection starts must not start one.
        let hidden = Task { await metadata.loadWhileVisible(movedFile) }
        hidden.cancel()
        await hidden.value
        precondition(inspections.calls == 0 && metadata.metadata(for: movedFile)?.sampleRate == 8000,
                     "A cancelled row inspection must keep cached metadata without native work")
        metadata.load(movedFile)
        await until { metadata.metadata(for: movedFile)?.sampleRate == 16000 }
        precondition(inspections.calls == 1, "Changed source stats require native fallback until re-indexing")
        store.indexFolder(store.folders[0])
        await store.waitForIndexing()
        await store.waitForSearch()
        let changedFile = store.selectedFile!
        metadata.load(changedFile)
        await until { metadata.metadata(for: changedFile) != nil }
        precondition(metadata.metadata(for: changedFile)?.sampleRate == 16000 && inspections.calls == 1,
                     "A refreshed catalog must resume serving technical metadata")
        store.browseSelects(kind: UInt32(WS_SELECTS_FAVOURITE))
        await store.waitForSearch()
        precondition(store.results.map(\.id) == [file.id])
        store.removeSelectsReference(saved)
        await store.waitForSelects()
        await store.waitForSearch()
        precondition(store.selectsDocument.sources.isEmpty && store.favouritePaths.isEmpty && store.results.isEmpty,
                     "Removing a reference must refresh annotations, favourites and active browse results")
        precondition(preferences.stringArray(forKey: "ws_favourites_v1") == [])
        let retainedAudio = try Data(contentsOf: new)
        precondition(retainedAudio == bytes, "Removing annotations must preserve source media")
        store.search("")
        await store.waitForSearch()
        precondition(store.results.map(\.id) == [file.id], "The indexed sound must remain searchable")
        // A watcher hint for one folder reaches the core's subtree scan through
        // C strings, including non-ASCII names, and retains files outside it.
        let pack = sounds.appendingPathComponent("Pack 雨")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        var other = bytes
        other[other.count - 1] = 1
        try other.write(to: pack.appendingPathComponent("AIRBlow_pack.wav"))
        store.indexFolder(store.folders[0], automatic: true, rescan: .subtrees(["Pack 雨"]))
        await store.waitForIndexing()
        store.search("")
        await store.waitForSearch()
        precondition(store.results.count == 2 && store.results.contains { $0.id == file.id }
                     && store.results.contains { $0.path == pack.appendingPathComponent("AIRBlow_pack.wav").path },
                     "A subtree scan must add its files and keep the rest of the library")
        await store.shutdown()
        print("PASS: saved reference removal preserves indexed audio and refreshes annotation browsing")
        print("PASS: portable favourites, Unicode tags and saved ranges round trip and follow verified IDs")
        print("PASS: indexed metadata avoids native inspection and rejects changed sources until refresh")
        print("PASS: real core rename preserves native favourites, selected ID, range and playhead")
    }

    private static func shutdownDrainsScanning() async {
        let source = EventSource()
        let scan = BlockingScan()
        let suite = "wavesearch-watch-shutdown-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let folder = LibraryFolder(id: 1, name: "Fixture", path: "/fixture", fileCount: 1, isMissing: false)
        let backend = LibraryBackend(
            open: { _, _ in .init(opened: true, folders: [folder], scopes: [1: URL(fileURLWithPath: "/fixture")]) },
            remove: { _ in nil }, authorize: { .init(folder: $0) },
            availability: { $0.map { .init(id: $0.id, path: $0.path, isMissing: false) } },
            releaseScope: { _ in scan.record("scope-release") }, close: { scan.record("close") },
            scan: { _, _, _, _, _, _ in scan.run(); return .init(result: 0, count: 1) }
        )
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        let store = AppStore(backend: backend, preferences: preferences, startsRefinement: false,
                             watchSource: source.source, searchBackend: { _, _ in SearchOutcome(needsRefinement: false) })
        store.bootstrap()
        await store.waitUntilStarted()
        await until { scan.events.contains("scan-start") }
        store.search("foreground request")
        precondition(store.progress.indexingPhase == "Waiting for foreground work" && source.stops == 0,
                     "Foreground requests must cancel an automatic scan and keep its watcher alive")
        let obsolete = source.receive
        var drained = false
        let shutdown = Task { await store.shutdown(); drained = true }
        await until { source.stops == 1 }
        precondition(!drained && !scan.events.contains("close") && !scan.events.contains("scope-release"))
        obsolete?(.init(requiresFullScan: true))
        scan.release()
        await shutdown.value
        precondition(scan.events == ["scan-start", "scan-end", "close", "scope-release"])
        precondition(source.stops == 1)
        print("PASS: native source stops before admitted scanning drains, then core close/scope release")
    }

    /// A search that defers an automatic scan must not leave the header status
    /// button hidden once the cancelled scan's message expires.
    private static func deferredScanKeepsStatusVisible() async {
        let source = EventSource()
        let scan = BlockingScan()
        // The search stays in flight, as while someone keeps typing, so the
        // watcher does not retry the deferred scan before its message expires.
        let search = BlockingScan()
        let suite = "wavesearch-watch-deferred-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let folder = LibraryFolder(id: 1, name: "Fixture", path: "/fixture", fileCount: 1, isMissing: false)
        let backend = LibraryBackend(
            open: { _, _ in .init(opened: true, folders: [folder], scopes: [1: URL(fileURLWithPath: "/fixture")]) },
            remove: { _ in nil }, authorize: { .init(folder: $0) },
            availability: { $0.map { .init(id: $0.id, path: $0.path, isMissing: false) } },
            releaseScope: { _ in }, close: {},
            scan: { _, _, _, _, _, _ in scan.run(); return .init(result: -1, count: 0, error: "Cancelled") }
        )
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        let store = AppStore(backend: backend, preferences: preferences, startsRefinement: false,
                             watchSource: source.source, searchBackend: { _, _ in search.run(); return SearchOutcome(needsRefinement: false) })
        store.bootstrap()
        await store.waitUntilStarted()
        await until { scan.events.contains("scan-start") }
        store.search("foreground request")
        scan.release()
        await until { store.progress.indexingPhase != "Waiting for foreground work" }
        let expected = store.progress.refinementSnapshot
        precondition(store.progress.isVisible && store.progress.indexingPhase == expected.phase
                     && store.progress.indexingProgress == expected.detail,
                     "An expired scan message must return to the refinement status, not hide it")
        search.release()
        await store.shutdown()
    }

    private static func nativeEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-native-events-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        final class Observed { var value = false }
        let observed = Observed()
        guard let stop = LibraryWatchSource.live.start([root.path], { event in
            Task { @MainActor in if event.requiresFullScan || !event.paths.isEmpty { observed.value = true } }
        }) else {
            FileHandle.standardError.write(Data("FAIL: FSEvents unavailable on this host\n".utf8))
            exit(2)
        }
        defer { stop() }
        try Data([0]).write(to: root.appendingPathComponent("AIRBlow_new.wav"))
        await until { observed.value }
        print("PASS: native FSEvents delivered a disposable audio-file change")
    }
}
