import Foundation
import Combine
import AVFoundation
import CoreAudio
import AppKit
import Observation
import WaveSearchKit
import Darwin

private nonisolated final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        lock.lock()
        fired = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if fired { lock.unlock(); continuation.resume() }
            else { waiters.append(continuation); lock.unlock() }
        }
    }
}

private nonisolated final class Gate: @unchecked Sendable {
    let entered = Signal()
    private let semaphore = DispatchSemaphore(value: 0)
    func block() {
        precondition(!Thread.isMainThread, "Blocking library work must not run on the UI thread")
        entered.fire()
        semaphore.wait() // Intentionally ignores Task cancellation.
    }
    func release() { semaphore.signal() }
}

private nonisolated final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ entry: String) {
        precondition(!Thread.isMainThread, "Backend operation \(entry) ran on the UI thread")
        lock.lock(); entries.append(entry); lock.unlock()
    }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    func count(_ entry: String) -> Int { values.filter { $0 == entry }.count }
}

struct AppStoreLifecycleCheck {
    private static let suite = "WaveSearch-Lifecycle-Check-\(UUID().uuidString)"
    private static let preferences = UserDefaults(suiteName: suite)!
    private static let folder = LibraryFolder(id: 1, name: "Fixture", path: "/fixture", fileCount: 3, isMissing: false)

    @MainActor static func main() async throws {
        setbuf(stdout, nil) // Preserve completed checks if a later assertion aborts.
        defer { preferences.removePersistentDomain(forName: suite) }
        // Timeout is only a deadlock backstop, not a latency assertion.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
            FileHandle.standardError.write(Data("FAIL: lifecycle check timed out\n".utf8))
            exit(2)
        }
        if CommandLine.arguments.contains("--preview-only") {
            try await previewPlaybackChecks()
            return
        }
        try savedPreferencesRemainCompatible()
        await stateSliceIsolationChecks()
        try await appearancePreferencesPersistAndRefresh()
        await searchMemoryPersists()
        await registryDrainsUncooperativeWork()
        await startupIsAsyncAndIdempotent()
        await shutdownWaitsForOpening()
        await failedStartupCanRetry()
        await shutdownBeforeStartup()
        await removalDrainsHostWork()
        await shutdownWaitsForRemoval()
        await failedRemovalPreservesLibrary()
        await shutdownDrainsPendingRecovery()
        await availabilityIsCachedCoalescedAndFresh()
        await lexicalResultsPrecedeRefinementDebounce()
        await resultLocationsFollowLibraryRoots()
        await searchesAreBoundedStagedAndDrained()
        await browsingAppendsPagesAndRetries()
        await playbackPreparationIsBoundedAndDrained()
        try await editorClipboardPublication()
        try await previewPlaybackChecks()
        try await externalAudioExamples()
        try await hostDecodedRefinement()
        try await liveLibrarySmokeTest()
        try await refinementProgressesBeforeWaveformBacklogDrains()
        try await waveformDragExportsRealSelectionURL()
        print("PASS: library lifecycle (startup, removal, shutdown, blocked work, availability, preferences)")
    }

    @MainActor private static func stateSliceIsolationChecks() async {
        let store = AppStore(storageDirectory: URL(fileURLWithPath: NSTemporaryDirectory()),
                             backend: fakeBackend(Events()), preferences: preferences,
                             startsRefinement: false, watchesLibraries: false)
        var storeChanges = 0
        var searchChanges = 0
        var selectsChanges = 0
        var recoveryChanges = 0
        var settingsChanges = 0
        let c1 = store.objectWillChange.sink { _ in storeChanges += 1 }
        let c2 = store.selects.objectWillChange.sink { _ in selectsChanges += 1 }
        let c3 = store.recovery.objectWillChange.sink { _ in recoveryChanges += 1 }
        let c4 = store.settings.objectWillChange.sink { _ in settingsChanges += 1 }
        let c5 = store.search.objectWillChange.sink { _ in searchChanges += 1 }
        defer { _ = (c1, c2, c3, c4, c5) }

        store.showsSelects = true
        store.selects.status = "Saved"
        store.recovery.status = "OK"
        store.setKeepsLibrariesUpdated(false)
        store.setRefinementMode(.complete)

        precondition(storeChanges == 0, "Mutating selects/recovery/settings slices must not invalidate AppStore")
        precondition(selectsChanges >= 2, "SelectsState must publish its own mutations")
        precondition(recoveryChanges >= 1, "RecoveryState must publish its own mutations")
        precondition(settingsChanges >= 2, "SettingsState must publish its own mutations")

        // The results list and player observe SearchState, not AppStore.
        store.folders = [folder]
        searchChanges = 0
        store.isSidebarVisible.toggle()
        store.lastBackendError = "Sidebar error"
        store.folders = [LibraryFolder(id: 1, name: "Fixture", path: "/fixture", fileCount: 9, isMissing: false)]
        precondition(storeChanges >= 3 && searchChanges == 0,
                     "Sidebar, error and file-count changes must not invalidate search results or the player")
        store.folders = [LibraryFolder(id: 1, name: "Renamed", path: "/fixture", fileCount: 9, isMissing: false)]
        precondition(searchChanges == 1, "A renamed library must refresh result locations")

        storeChanges = 0
        store.query = "rain"
        store.selectedFolderId = 1
        store.selectedFile = SoundFile(id: 1, folderId: 1, path: "/fixture/rain.wav", name: "rain.wav", durationMs: 0, contentHash: 1)
        // The query, the folder with its location, and the sound with its row.
        precondition(storeChanges == 0 && searchChanges == 5, "SearchState must publish search mutations without invalidating AppStore")
        await store.shutdown()
        print("PASS: AppStore state slices isolate search, sidebar, selects, recovery and settings mutations")
    }

    private static func fakeBackend(_ events: Events) -> LibraryBackend {
        let folder = folder
        return LibraryBackend(
            open: { _, _ in
                events.add("open")
                return .init(opened: true, folders: [folder], scopes: [1: URL(fileURLWithPath: "/fixture")])
            },
            remove: { _ in events.add("remove"); return nil },
            authorize: { .init(folder: $0) },
            availability: { folders in
                events.add("probe")
                return folders.map { .init(id: $0.id, path: $0.path, isMissing: false) }
            },
            releaseScope: { _ in events.add("release") },
            close: { events.add("close") }
        )
    }

    private static func makeStore(_ backend: LibraryBackend,
                                  searchBackend: @escaping SearchRequest.Backend = { SearchRequest.execute($0, lexicalOnly: $1) },
                                  searchRefinementWait: @escaping SearchRequest.RefinementWait = { try await SearchRequest.waitForRefinement(until: $0) }) async -> AppStore {
        // The production app owns one store. Tests exercise successive lifetimes.
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        return AppStore(storageDirectory: URL(fileURLWithPath: NSTemporaryDirectory()),
                        backend: backend, preferences: preferences, startsRefinement: false, watchesLibraries: false, searchBackend: searchBackend,
                        searchRefinementWait: searchRefinementWait)
    }

    private static func startedStore(_ backend: LibraryBackend) async -> AppStore {
        let store = await makeStore(backend)
        store.bootstrap()
        await store.waitUntilStarted()
        await store.waitForAvailability()
        precondition(store.isReady)
        return store
    }

    private static func waitForShutdownAdmission(_ store: AppStore) async {
        for await stopping in store.$isShuttingDown.values where stopping { return }
    }

    private static func savedPreferencesRemainCompatible() throws {
        let old = Data(#"[{"id":1,"name":"Fixture","path":"/fixture","fileCount":3}]"#.utf8)
        let decoded = try JSONDecoder().decode([LibraryFolder].self, from: old)
        precondition(decoded[0].isMissing, "Unprobed availability must be conservative")
        let saved = String(decoding: try JSONEncoder().encode([folder]), as: UTF8.self)
        precondition(!saved.contains("isMissing"), "Availability is not persisted")
    }

    @MainActor private static func searchMemoryPersists() async {
        let suite = "wavesearch-searches-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let memory = SearchMemory(preferences: preferences)
        func remember(_ query: String, useful: Bool = true) async {
            memory.settle(query, after: .zero) { useful }
            try? await Task.sleep(for: .milliseconds(30))
        }
        memory.settle("superseded", after: .seconds(60)) { true }
        await remember("rai")
        await remember("rain")
        await remember("nothing matches", useful: false)
        precondition(memory.recent == ["rain"], "A pause while typing leaves one entry")
        for index in 0..<20 { await remember("query \(index)!") }
        await remember("query 10!")
        precondition(memory.recent.count == SearchMemory.recentLimit && memory.recent.prefix(2) == ["query 10!", "query 19!"])
        let saved = SavedSearch(query: "door -metal", folderId: 3)
        memory.toggle(saved)
        memory.toggle(SavedSearch(query: "door", folderId: nil))
        memory.toggle(SavedSearch(query: "door", folderId: nil))
        let reopened = SearchMemory(preferences: preferences)
        precondition(reopened.saved == [saved] && reopened.recent == memory.recent)
        reopened.clearRecent()
        precondition(SearchMemory(preferences: preferences).recent.isEmpty)
        print("PASS: saved and recent searches")
    }

    private static func registryDrainsUncooperativeWork() async {
        let registry = BlockingWorkRegistry()
        let oldGeneration = registry.generation
        let gate = Gate()
        let operation = Task { await registry.run { gate.block(); return 42 } }
        await gate.entered.wait()
        operation.cancel()
        registry.suspend()
        precondition(registry.activeCount == 1, "Cancel does not mean complete")
        let rejected: Int? = await registry.run { preconditionFailure("Admission after suspend") }
        precondition(rejected == nil)
        let drain1 = Task { await registry.suspendAndDrain() }
        let drain2 = Task { await registry.suspendAndDrain() }
        drain1.cancel()
        gate.release()
        let result = await operation.value
        precondition(result == 42)
        await drain1.value
        await drain2.value
        precondition(registry.activeCount == 0)
        registry.resume()
        let obsolete: Int? = await registry.run(expectedGeneration: oldGeneration) {
            preconditionFailure("Old scheduled work admitted after suspend/resume")
        }
        precondition(obsolete == nil)
        let resumed = await registry.run { 7 }
        precondition(resumed == 7)
    }

    private static func startupIsAsyncAndIdempotent() async {
        let events = Events(), open = Gate(), close = Gate()
        var backend = fakeBackend(events)
        let initialOpen = backend.open
        backend.open = { path, data in open.block(); return initialOpen(path, data) }
        backend.close = { close.block(); events.add("close") }
        let store = await makeStore(backend)
        store.bootstrap()
        store.bootstrap()
        await open.entered.wait()
        // Executing this assertion on MainActor while open is blocked proves responsiveness.
        precondition(!store.isReady && !store.canModifyLibraries)
        open.release()
        await store.waitUntilStarted()
        precondition(store.isReady)
        store.bootstrap()
        precondition(events.count("open") == 1)
        let shutdown = Task { await store.shutdown() }
        await close.entered.wait()
        precondition(store.isShuttingDown && !store.isReady)
        precondition(events.count("release") == 0)
        close.release()
        await shutdown.value
        await store.shutdown()
        precondition(events.count("close") == 1 && events.count("release") == 1)
    }

    private static func shutdownWaitsForOpening() async {
        let events = Events(), open = Gate()
        var backend = fakeBackend(events)
        let initialOpen = backend.open
        backend.open = { path, data in open.block(); return initialOpen(path, data) }
        let store = await makeStore(backend)
        store.bootstrap()
        await open.entered.wait()
        let shutdown = Task { await store.shutdown() }
        await waitForShutdownAdmission(store)
        precondition(events.count("close") == 0)
        store.bootstrap() // Cannot register another initialization while terminating.
        open.release()
        await shutdown.value
        precondition(!store.isReady && store.folders.isEmpty)
        precondition(events.values == ["open", "close", "release"])
    }

    private static func failedStartupCanRetry() async {
        let events = Events()
        var backend = fakeBackend(events)
        backend.open = { _, _ in
            events.add("open")
            return .init(opened: events.count("open") > 1, error: events.count("open") == 1 ? "Fixture open error" : nil)
        }
        let store = await makeStore(backend)
        store.bootstrap()
        await store.waitUntilStarted()
        precondition(!store.isReady && store.lastBackendError == "Fixture open error")
        store.bootstrap()
        await store.waitUntilStarted()
        precondition(store.isReady && store.lastBackendError == nil && events.count("open") == 2)
        await store.shutdown()
        precondition(events.count("close") == 1)
    }

    private static func shutdownBeforeStartup() async {
        let events = Events()
        let store = await makeStore(fakeBackend(events))
        await store.shutdown()
        store.bootstrap()
        await store.waitUntilStarted()
        precondition(events.values.isEmpty && !store.canUseLibrary)
    }

    private static func removalDrainsHostWork() async {
        let events = Events(), host = Gate(), removal = Gate()
        var backend = fakeBackend(events)
        backend.remove = { _ in
            precondition(events.count("host-finished") == 1, "Remove raced a host file reader")
            removal.block()
            events.add("remove")
            return nil
        }
        let store = await startedStore(backend)
        let reading = Task {
            await BlockingWorkRegistry.hostFiles.run { host.block(); events.add("host-finished") }
        }
        await host.entered.wait()
        store.removeFolder(folder)
        precondition(store.isLibraryChanging && !store.canModifyLibraries)
        store.removeFolder(folder) // Overlapping removal is rejected.
        host.release()
        await removal.entered.wait()
        precondition(store.folders.count == 1 && events.count("release") == 0)
        removal.release()
        await store.waitForLibraryChange()
        _ = await reading.value
        precondition(store.folders.isEmpty && store.canModifyLibraries)
        precondition(events.count("remove") == 1 && events.count("release") == 1)
        await store.shutdown()
        precondition(events.count("release") == 1)
    }

    private static func shutdownWaitsForRemoval() async {
        let events = Events(), removal = Gate()
        var backend = fakeBackend(events)
        backend.remove = { _ in removal.block(); events.add("remove"); return nil }
        let store = await startedStore(backend)
        store.removeFolder(folder)
        await removal.entered.wait()
        let shutdown = Task { await store.shutdown() }
        await waitForShutdownAdmission(store)
        precondition(events.count("close") == 0)
        removal.release()
        await shutdown.value
        precondition(events.count("close") == 1 && events.count("release") == 1)
        precondition(!store.canUseLibrary)
    }

    private static func failedRemovalPreservesLibrary() async {
        let events = Events()
        var backend = fakeBackend(events)
        backend.remove = { _ in events.add("remove"); return "Fixture removal error" }
        let store = await startedStore(backend)
        store.removeFolder(folder)
        await store.waitForLibraryChange()
        precondition(store.canModifyLibraries && store.folders.count == 1)
        precondition(store.lastBackendError == "Fixture removal error")
        precondition(events.count("release") == 0)
        await store.shutdown()
    }

    private static func shutdownDrainsPendingRecovery() async {
        let events = Events(), reader = Gate()
        let store = await startedStore(fakeBackend(events))
        let reading = Task {
            await BlockingWorkRegistry.hostFiles.run { reader.block(); events.add("host-finished") }
        }
        await reader.entered.wait()
        store.clearWaveformCache()
        let shutdown = Task { await store.shutdown() }
        await waitForShutdownAdmission(store)
        precondition(events.count("close") == 0)
        reader.release()
        await shutdown.value
        _ = await reading.value
        precondition(store.recoveryError == nil, "Recovery ran against the fake backend after shutdown admission")
        precondition(events.count("close") == 1 && events.count("release") == 1)
    }

    private static func appearancePreferencesPersistAndRefresh() async throws {
        let appearance = AppearancePreferences(preferences: preferences)
        appearance.mode = .dark
        appearance.theme = .ember
        let reopened = AppearancePreferences(preferences: preferences)
        precondition(reopened.mode == .dark && reopened.theme == .ember,
                     "Appearance preferences did not survive reopening")
        let changed = Signal()
        withObservationTracking { _ = reopened.theme } onChange: { changed.fire() }
        reopened.theme = .violet
        await changed.wait()
        preferences.set("unknown", forKey: "ws_color_theme_v1")
        precondition(AppearancePreferences(preferences: preferences).theme == .default,
                     "An unknown saved theme was not replaced by the default")
        print("PASS: appearance preferences persist, invalidate observation, and recover an unknown theme")
    }

    private static func playbackPreparationIsBoundedAndDrained() async {
        let first = Gate(), newest = Gate(), events = Events()
        let player = PlayerController(prepare: { url, _ in
            events.add(url.lastPathComponent)
            if url.lastPathComponent == "A" { first.block() } else { newest.block() }
            precondition(Task.isCancelled, "Stop/replacement must reach detached playback preparation")
            return nil
        })
        func file(_ name: String) -> SoundFile {
            SoundFile(id: 1, folderId: 1, path: "/fixture/\(name)", name: name, durationMs: 0, contentHash: 1)
        }
        player.load(file("A"))
        await first.entered.wait()
        player.load(file("B"))
        player.load(file("C"))
        precondition(events.values == ["A"])
        first.release()
        await newest.entered.wait()
        precondition(events.values == ["A", "C"] && player.currentFile?.name == "C")
        var drained = false
        let entered = Signal()
        let drain = Task {
            entered.fire()
            await player.stopAndDrain()
            drained = true
        }
        await entered.wait()
        precondition(!drained && player.currentFile == nil)
        player.load(file("D")) // A delayed view task cannot restart a suspended player.
        precondition(player.currentFile == nil)
        newest.release()
        await drain.value
        precondition(drained && events.values == ["A", "C"])
    }

    private static func previewPlaybackChecks() async throws {
        try await selectionAuditioning(native: false)
        // A present but non-rendering device makes AVFoundation raise an
        // Objective-C exception that aborts the whole suite, so native output
        // runs only when requested.
        guard CommandLine.arguments.contains("--native-audio") else {
            print("SKIP: native preview playback; use --native-audio on a Mac whose output device renders")
            return
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            let message = "Native audio output unavailable (CoreAudio status=\(status), default device=\(device))"
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(2)
        }
        try await selectionAuditioning(native: true)
    }

    private static func selectionAuditioning(native: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-audition-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "wavesearch-audition-\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        try await Task.detached {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
            buffer.frameLength = 48000
            buffer.floatChannelData![0].initialize(repeating: 0, count: 48000)
            for name in ["A", "B", "C", "D", "E", "F"] {
                let file = try AVAudioFile(forWriting: root.appendingPathComponent("\(name).wav"), settings: format.settings)
                try file.write(from: buffer)
            }
        }.value
        let first = Gate(), latest = Gate(), paused = Gate(), automatic = Gate(), events = Events()
        let clock = PreviewTestClock()
        let player = PlayerController(preferences: prefs, prepare: { url, channel in
            let name = url.deletingPathExtension().lastPathComponent
            events.add(name)
            // Return a prepared transport after cancellation to exercise stale delivery.
            if events.count(name) == 1 {
                if name == "A" { first.block() }
                if name == "C" { latest.block() }
                if name == "D" { paused.block() }
                if name == "F" { automatic.block() }
            }
            if !native {
                return PreparedPreviewPlayer(PreviewTestPlayback(name: name, clock: clock, acceptsPlayback: name != "E", soloChannel: channel),
                                             channelNames: name == "C" ? ["Boom", "", "Lav 1"] : [])
            }
            guard let audio = try? PitchedPreviewPlayback(url: url, channel: channel) else { return nil }
            return PreparedPreviewPlayer(audio)
        })
        func file(_ name: String, id: Int = 1) -> SoundFile {
            SoundFile(id: id, folderId: 1, path: root.appendingPathComponent("\(name).wav").path,
                      name: "\(name).wav", durationMs: 1000, contentHash: Int64(id))
        }
        func ready() async {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while player.isPreparing && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(2))
            }
            precondition(!player.isPreparing, "Playback preparation did not complete")
        }
        func advance(_ seconds: Double) async throws {
            if native {
                try await Task.sleep(for: .seconds(seconds))
            } else {
                clock.advance(seconds)
                player.refreshPlaybackPosition()
            }
        }
        precondition(!player.autoplayOnSelect)
        player.setVolume(0)
        player.load(file("A"), autoplay: true)
        await first.entered.wait()
        player.load(file("B"), autoplay: true)
        player.setAutoplayOnSelect(true)
        player.load(file("C"))
        player.seek(to: 0.25)
        player.markIn()
        player.seek(to: 0.45)
        player.markOut()
        player.playFromSelectionStart() // Return during preparation must be remembered.
        precondition(player.selection == 0.25...0.45 && !player.isPlaying)
        first.release()
        await latest.entered.wait()
        precondition(events.values == ["A", "C"] && !player.isPlaying)
        player.setAutoplayOnSelect(false)
        latest.release()
        await ready()
        precondition(player.currentFile?.name == "C.wav" && player.isPlaying && player.progress >= 0.25,
                     "Disabling autoplay must preserve explicit Return playback from the in point")
        if !native {
            precondition(clock.playedNames == ["C"] && clock.firstStart == 0.25,
                         "Only the newest transport should receive play at its in point")
        }
        player.setPitchSemitones(99)
        precondition(player.pitchSemitones == 12 && player.pitchAvailable)
        if !native { precondition(clock.lastPitch == 1200) }
        player.setPreviewRate(.double)
        if native {
            try await advance(0.24)
        } else {
            try await advance(0.06)
            precondition(player.isPlaying && abs(player.progress - 0.37) < 0.001,
                         "Double-rate playback did not advance the transport at 2x")
            try await advance(0.18)
        }
        precondition(!player.isPlaying && abs(player.progress - 0.45) < 0.001,
                     "Non-looping preview did not stop at the out point")
        player.setPitchSemitones(-99)
        precondition(player.pitchSemitones == -12)
        if !native { precondition(clock.lastPitch == -1200) }
        player.setPitchSemitones(0)
        player.setLoops(true)
        player.playFromSelectionStart()
        try await advance(0.30)
        precondition(player.isPlaying && player.progress >= 0.25 && player.progress < 0.55,
                     "Range loop failed: playing=\(player.isPlaying) progress=\(player.progress)")
        player.setSelection(nil)
        player.playFromSelectionStart()
        try await advance(0.65)
        precondition(player.isPlaying && player.progress < 1, "Whole-file looping stopped at EOF")
        player.setLoops(false)
        if !native {
            // A channel takes over where the sound was, and playback goes on.
            player.setSoloChannel(7)
            precondition(player.soloChannel == nil, "A missing channel was accepted")
            player.setSelection(0.2...0.9)
            player.playFromSelectionStart()
            try await advance(0.1)
            let starts = clock.playedNames.count
            player.setSoloChannel(2)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while clock.playedNames.count == starts && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            precondition(player.isPlaying && player.soloChannel == 2 && abs(player.progress - 0.4) < 0.001 && player.selection == 0.2...0.9,
                         "Solo lost the position at double rate: \(player.progress)")
            player.setSoloChannel(0)
            precondition(player.isPlaying && player.soloChannel == 0 && clock.playedNames.count == starts + 1, "Another channel needs no new player")
            player.setSelection(nil)
        }
        player.stopPlayback()
        player.load(file("D"), autoplay: true)
        precondition(player.soloChannel == nil && player.channelNames.isEmpty)
        await paused.entered.wait()
        precondition(player.selection == nil)
        player.stopPlayback()
        paused.release()
        await ready()
        precondition(!player.isPlaying, "Pause during preparation did not revoke queued playback")
        player.setAutoplayOnSelect(true)
        player.load(file("F"))
        await automatic.entered.wait()
        player.setAutoplayOnSelect(false)
        automatic.release()
        await ready()
        precondition(!player.isPlaying, "Disabling autoplay did not revoke preference-driven playback")
        if !native {
            player.load(file("E"), autoplay: true)
            await ready()
            precondition(!player.isPlaying, "A rejected transport start must not report playback")
            player.playFromSelectionStart()
            precondition(!player.isPlaying, "Retrying failed output must preserve stopped state")
        }
        player.setAutoplayOnSelect(true)
        precondition(PlayerController(preferences: prefs).autoplayOnSelect, "Autoplay preference did not persist")
        // Warm generated WAVs; this measures the native play() handoff, not
        // physical audio output or cold/removable-storage first-audio latency.
        var samples: [Double] = []
        for index in 0..<(native ? 5 : 1) {
            let started = ContinuousClock.now
            player.load(file("A", id: index + 10))
            await ready()
            precondition(player.isPlaying)
            let elapsed = started.duration(to: .now).components
            samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
        samples.sort()
        if native {
            print("audition warm_generated_wav selection_to_play_handoff_ms p50=\(samples[2]) p95=\(samples[4])")
        }
        await player.stopAndDrain()
        precondition(!player.isPlaying && player.currentFile == nil && player.selection == nil)
        print("PASS: \(native ? "native" : "controlled-clock") newest-source autoplay, deferred Return with autoplay turned off, in/out marks, range/whole-file loops, rate, pause and drain")
    }

    private static func resultLocationsFollowLibraryRoots() async {
        let store = await makeStore(fakeBackend(Events()))
        store.bootstrap()
        await store.waitUntilStarted()
        func location(_ path: String, folder: Int = 1) -> String {
            store.libraryLocation(for: SoundFile(id: 1, folderId: folder, path: path, name: "x", durationMs: 0, contentHash: 1))
        }
        precondition(location("/fixture/rain.wav") == "Fixture")
        precondition(location("/fixture/Weather/Rain/rain.wav") == "Fixture/Weather/Rain")
        precondition(location("/elsewhere/rain.wav") == "Fixture")
        precondition(location("/fixture/rain.wav", folder: 9) == "Library")
        store.folders = [LibraryFolder(id: 1, name: "Renamed", path: "/library/../fixture", fileCount: 1, isMissing: false)]
        precondition(location("/fixture/Weather/rain.wav") == "Renamed/Weather",
                     "Locations follow folder changes and resolve against a normalized root")
        await store.shutdown()
    }

    private static func lexicalResultsPrecedeRefinementDebounce() async {
        let events = Events(), waiting = Signal(), resume = Signal()
        let marker = SoundFile(id: 1, folderId: 1, path: "/fixture/impact.wav", name: "Impact", durationMs: 0, contentHash: 1)
        let store = await makeStore(fakeBackend(events), searchBackend: { request, lexical in
            if case .text = request.kind {
                events.add(lexical ? "lexical" : "hybrid")
                return SearchOutcome(files: [marker], needsRefinement: lexical)
            }
            return SearchOutcome(needsRefinement: false)
        }, searchRefinementWait: { _ in
            waiting.fire()
            await resume.wait()
            try Task.checkCancellation()
        })
        store.bootstrap()
        await store.waitUntilStarted()
        store.search("impact")
        await waiting.wait()
        precondition(store.results == [marker] && store.isSearching,
                     "Filename results must be visible while semantic refinement is debounced")
        precondition(events.count("hybrid") == 0, "Semantic refinement must wait for the debounce")
        store.search("")
        resume.fire()
        await store.waitForSearch()
        precondition(events.count("hybrid") == 0, "Superseded refinement must never start")
        await store.shutdown()
    }

    private static func searchesAreBoundedStagedAndDrained() async {
        let events = Events(), hybrid = Gate(), browse = Gate(), example = Gate()
        let marker = SoundFile(id: 1, folderId: 1, path: "/fixture/lexical.wav", name: "Lexical", durationMs: 0, contentHash: 1)
        let store = await makeStore(fakeBackend(events), searchBackend: { request, lexical in
            switch request.kind {
            case .text(let text):
                events.add("\(text)-\(lexical ? "lexical" : "hybrid")")
                if lexical { return SearchOutcome(files: [marker]) }
                hybrid.block()
            case .browse, .selects:
                events.add("browse")
                browse.block()
            case .example:
                events.add("example")
                example.block()
            }
            // After cancellation the real C boundary must reject even a call
            // that has not been dispatched yet, without touching the fake DB.
            let cancelled = SearchRequest.execute(request, lexicalOnly: lexical)
            precondition(cancelled.cancelled, "Replacement did not signal the real C request")
            return SearchOutcome(error: "obsolete failure") // Ignore cancellation deliberately.
        })
        store.bootstrap()
        await store.waitUntilStarted()
        store.search("A")
        await hybrid.entered.wait()
        precondition(store.results == [marker] && store.isSearching, "Lexical stage must precede hybrid completion")
        store.search("B")
        // The next keystroke's lexical stage must not wait behind A's
        // uncancellable hybrid call; B's own hybrid stage queues behind it.
        while events.count("B-lexical") == 0 { await Task.yield() }
        store.search("C")
        store.selectedFolderId = 1
        store.search("") // Browse supersedes C and every queued hybrid stage.
        await browse.entered.wait()
        hybrid.release()
        precondition(events.count("B-hybrid") == 0 && events.count("C-hybrid") == 0, "Superseded hybrid stages must never start")
        precondition(store.lastBackendError == nil && store.results == [marker])
        store.searchByExample(marker)
        store.searchByExample(marker) // Only the newest example may start.
        precondition(events.count("example") == 0)
        browse.release()
        await example.entered.wait()
        let shutdown = Task { await store.shutdown() }
        await waitForShutdownAdmission(store)
        precondition(events.count("close") == 0, "Shutdown must drain the active native search")
        example.release()
        await shutdown.value
        precondition(events.count("example") == 1 && events.count("close") == 1)
        precondition(store.lastBackendError == nil, "Obsolete failures must not publish")
    }

    private static func editorClipboardPublication() async throws {
        BlockingWorkRegistry.hostFiles.resume()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-clipboard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!
        buffer.frameLength = 2048
        buffer.floatChannelData![0].initialize(repeating: 0.25, count: 2048)
        do {
            let audio = try AVAudioFile(forWriting: source, settings: format.settings)
            try audio.write(from: buffer)
        }
        let file = SoundFile(id: 1, folderId: 1, path: source.path, name: "source.wav", durationMs: 43, contentHash: 1)
        // Capture publication without requiring the system pasteboard service.
        var published: URL?
        // A stand-in for Resolve's interpreter keeps the script it was given.
        let interpreter = root.appendingPathComponent("fake editor.sh")
        let received = root.appendingPathComponent("received.lua")
        try "#!/bin/sh\ncp \"$2\" \"\(received.path)\"\necho 'WAVESEARCH ok'\n".write(to: interpreter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: interpreter.path)
        let inserter = TimelineInserter()
        inserter.insert([file], range: 0.25...0.75, duration: 2, in: TimelineEditor(id: UInt32(WS_EDITOR_RESOLVE), name: "Editor", program: interpreter),
                        behavior: .keepInPlace)
        while inserter.isInserting { try await Task.sleep(for: .milliseconds(10)) }
        precondition(inserter.status == String(localized: "Inserted at the playhead in \("Editor")"), inserter.status)
        let script = try String(contentsOf: received, encoding: .utf8)
        precondition(script.contains("start = 0.500000, stop = 1.500000") && !script.contains(file.path), "The script escapes the path and trims the original")

        let clipboard = AudioImportClipboard(writeURLs: { published = $0.first; return true })
        clipboard.copy(files: [file], range: 0.25...0.75, behavior: .keepInPlace)
        while clipboard.isCopying { await Task.yield() }
        precondition(published == source, "Keyboard copy must retain the full original URL in keep-in-place mode")
        clipboard.copy(files: [file], range: 0.25...0.75, behavior: .copyToExports)
        while clipboard.isCopying { await Task.yield() }
        let output = published!
        defer { try? FileManager.default.removeItem(at: output) }
        let clip = try AVAudioFile(forReading: output)
        precondition(clip.length == 1024 && clip.fileFormat.streamDescription.pointee.mBitsPerChannel == 24,
                     "Keyboard copy must export the same PCM24 range as dragging")
        published = nil
        clipboard.copy(files: [file], range: nil, behavior: .keepInPlace)
        clipboard.cancel()
        await Task.yield()
        precondition(published == nil, "Canceled selection must not replace the clipboard")
        clipboard.copy(files: [file], range: nil, behavior: .keepInPlace)
        await BlockingWorkRegistry.hostFiles.suspendAndDrain()
        BlockingWorkRegistry.hostFiles.resume()
        while clipboard.isCopying { await Task.yield() }
        precondition(published == nil, "Work from an older library generation must not replace the clipboard")
        var stillSelected = true
        clipboard.copy(files: [file], range: nil, behavior: .keepInPlace, canPublish: { stillSelected })
        stillSelected = false
        while clipboard.isCopying { await Task.yield() }
        precondition(published == nil, "A changed selection must reject publication even before its view disappears")
        precondition(FileManager.default.fileExists(atPath: source.path))
        print("PASS: keyboard editor copy preserves original URLs, trims PCM24 ranges, and rejects canceled/obsolete requests")
    }

    private static func waveformDragExportsRealSelectionURL() async throws {
        BlockingWorkRegistry.hostFiles.resume()
        let pasteboard = NSPasteboard(name: .init("wavesearch-drag-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        // Probe a plain system type before attributing a missing service to the
        // application's writer. Payload/export checks still run without pboard.
        let hasPasteboard = pasteboard.setString("wavesearch-probe", forType: .string)
        if !hasPasteboard {
            if CommandLine.arguments.contains("--native-pasteboard") {
                FileHandle.standardError.write(Data("FAIL: Native pasteboard service unavailable\n".utf8))
                exit(2)
            }
            print("SKIP: Native pasteboard service unavailable; use --native-pasteboard to require round trips")
        }
        func payloadURL(_ writer: any NSPasteboardWriting) -> URL {
            precondition(writer.writableTypes(for: pasteboard).contains(.fileURL), "Drag must advertise a file URL")
            guard let value = writer.pasteboardPropertyList(forType: .fileURL) as? String,
                  let url = URL(string: value), url.isFileURL else {
                preconditionFailure("Drag must serialize a valid file URL")
            }
            if hasPasteboard {
                pasteboard.clearContents()
                precondition(pasteboard.writeObjects([writer]))
                let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
                precondition(urls == [url], "Native pasteboard must preserve the file-URL payload")
            }
            return url
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-drag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("stereo source.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!
        buffer.frameLength = 2048
        for channel in 0..<2 {
            for frame in 0..<2048 { buffer.floatChannelData![channel][frame] = channel == 0 ? 0.25 : -0.25 }
        }
        do {
            let audio = try AVAudioFile(forWriting: source, settings: format.settings)
            try audio.write(from: buffer)
        }
        let file = SoundFile(id: 1, folderId: 1, path: source.path, name: source.lastPathComponent, durationMs: 43, contentHash: 1)
        precondition(AudioImportBehavior.current(preferences: preferences) == .keepInPlace)
        preferences.set(AudioImportBehavior.copyToExports.rawValue, forKey: AudioImportBehavior.preferenceKey)
        precondition(AudioImportBehavior.current(preferences: preferences) == .copyToExports)
        preferences.removeObject(forKey: AudioImportBehavior.preferenceKey)

        let originalPayload = try await dragPayloadForClip(
            file: file, startFraction: 0.25, endFraction: 0.75, behavior: .keepInPlace
        )
        precondition(payloadURL(originalPayload.writer) == source, "Keep-in-place waveform drags must reference the original file")

        func providerURL(_ behavior: AudioImportBehavior) async throws -> URL {
            let provider = itemProviderForAudioImport(file, behavior: behavior)
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadObject(ofClass: NSURL.self) { object, error in
                    if let url = object as? URL { continuation.resume(returning: url) }
                    else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                }
            }
        }
        let originalRowURL = try await providerURL(.keepInPlace)
        precondition(originalRowURL == source, "Result-row drags must reference the original file")
        let copiedURL = try await providerURL(.copyToExports)
        defer { try? FileManager.default.removeItem(at: copiedURL) }
        precondition(copiedURL != source && copiedURL.deletingLastPathComponent() == AudioClipStorage.directory)
        let originalData = try Data(contentsOf: source)
        let copiedData = try Data(contentsOf: copiedURL)
        precondition(copiedData == originalData, "Whole-file imports must copy the original bytes")
        let fullWaveformURL = try await audioImportURL(file: file, behavior: .copyToExports)
        defer { try? FileManager.default.removeItem(at: fullWaveformURL) }
        precondition(fullWaveformURL != copiedURL, "Separate copies must never overwrite previously imported media")
        let fullWaveformData = try Data(contentsOf: fullWaveformURL)
        precondition(fullWaveformData == originalData)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await audioImportURL(file: file, behavior: .keepInPlace)
        }
        do {
            _ = try await cancelled.value
            preconditionFailure("Cancelled imports must not publish a URL")
        } catch is CancellationError {}
        precondition(FileManager.default.fileExists(atPath: source.path), "Cancellation must never remove the original")

        let payload = try await dragPayloadForClip(
            file: file, startFraction: 0.25, endFraction: 0.75, behavior: .copyToExports
        )
        let outputURL = payloadURL(payload.writer)
        defer { try? FileManager.default.removeItem(at: outputURL) }
        precondition(outputURL != source && FileManager.default.fileExists(atPath: outputURL.path))
        let clip = try AVAudioFile(forReading: outputURL)
        precondition(clip.length == 1024 && clip.fileFormat.sampleRate == 48000 && clip.fileFormat.channelCount == 2)
        let stream = clip.fileFormat.streamDescription.pointee
        precondition(stream.mBitsPerChannel == 24 && stream.mFormatFlags & kAudioFormatFlagIsFloat == 0, "Editor exports must use PCM24 WAV")
        let read = AVAudioPCMBuffer(pcmFormat: clip.processingFormat, frameCapacity: 1024)!
        try clip.read(into: read)
        precondition(abs(read.floatChannelData![0][0] - 0.25) < 0.000001 && abs(read.floatChannelData![1][0] + 0.25) < 0.000001)
        precondition(!outputURL.path.hasPrefix(FileManager.default.temporaryDirectory.path), "A project may reference the exported clip after temporary files are cleaned")
        if hasPasteboard { print("PASS: native pasteboard file-URL round trips") }
        print("PASS: original import URLs, persistent whole-file copies, trimmed PCM24 selections, import preference")
    }

    private static func browsingAppendsPagesAndRetries() async {
        let events = Events()
        let files = (1...213).map { i in
            SoundFile(id: i, folderId: 1, path: "/fixture/\(i).wav", name: String(format: "file-%03d.wav", i), durationMs: 100, contentHash: Int64(i))
        }
        let store = await makeStore(fakeBackend(events), searchBackend: { request, _ in
            switch request.kind {
            case .browse where request.offset == 0:
                events.add("\(request.order.sort) \(request.order.descending)")
                return SearchOutcome(files: Array(files.prefix(200)), total: files.count, needsRefinement: false, hasMore: true)
            case .browse:
                precondition(request.offset == 200 && request.folderID == 1)
                events.add("page")
                if events.count("page") == 1 { return SearchOutcome(error: "retry page", needsRefinement: false) }
                return SearchOutcome(files: Array(files.suffix(14)), total: files.count, needsRefinement: false) // Repeats one file.
            default: return SearchOutcome(needsRefinement: false)
            }
        })
        store.bootstrap()
        await store.waitUntilStarted()
        store.selectedFolderId = 1
        store.search("")
        await store.waitForSearch()
        precondition(store.results.count == 200 && store.canBrowseMore)
        store.loadMore()
        await store.waitForSearch()
        precondition(store.results.count == 200 && store.canBrowseMore, "Failed page lost existing rows or disabled retry")
        store.loadMore()
        await store.waitForSearch()
        precondition(store.results.map(\.id) == files.map(\.id) && !store.canBrowseMore, "Pages were missing or duplicated")
        precondition(store.search.total == 213)
        store.selectRows([2, 5])
        precondition(store.search.selectedFiles.map(\.id) == [2, 5] && store.search.targets(of: files[1]).count == 2)
        store.selectRows([2, 5, 9])
        precondition(store.selectedFile?.id == 9, "The row added last goes to the player")
        precondition(store.search.targets(of: files[6]).map(\.id) == [7], "Actions on another row leave the selection alone")
        for expected in ["date true", "date false", "relevance false"] {
            store.sortResults(by: .date)
            await store.waitForSearch()
            precondition(store.search.selectedIDs == [2, 5, 9], "A refresh keeps the selection")
            precondition(events.count(expected) == (expected.hasPrefix("rel") ? 2 : 1) && store.results.count == 200, "Sorting restarts from the first page")
        }
        await store.shutdown()
    }

    /// Compressed library files are decoded once by AVFoundation and refined
    /// by the core like WAV: a lossless M4A copy matches its WAV source, and
    /// an undecodable file is recorded once instead of blocking the queue.
    private static func hostDecodedRefinement() async throws {
        var codec = kAudioFormatAppleLossless
        var size: UInt32 = 0
        let codecs = [kAudioFormatProperty_Encoders, kAudioFormatProperty_Decoders].allSatisfy { property in
            AudioFormatGetPropertyInfo(property, UInt32(MemoryLayout.size(ofValue: codec)), &codec, &size) == noErr && size > 0
        }
        guard codecs else {
            if CommandLine.arguments.contains("--native-codecs") {
                FileHandle.standardError.write(Data("FAIL: ALAC codecs unavailable for host-decoded refinement\n".utf8))
                exit(2)
            }
            print("SKIP: host-decoded refinement needs ALAC codecs; use --native-codecs to require them")
            return
        }
        let suite = "wavesearch-host-audio-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-host-audio-\(UUID().uuidString)")
        let sounds = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: sounds, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = sounds.appendingPathComponent("source.wav")
        try await Task.detached {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000)!
            buffer.frameLength = buffer.frameCapacity
            for frame in 0..<Int(buffer.frameLength) {
                let t = Double(frame) / 48000
                let phase = 2 * Double.pi * (180 * t + 900 * t * t)
                let value = Float(0.3 * sin(phase) + 0.2 * sin(phase * 1.71))
                buffer.floatChannelData![0][frame] = value
                buffer.floatChannelData![1][frame] = -value * 0.5
            }
            for (url, format) in [(wav, kAudioFormatLinearPCM), (sounds.appendingPathComponent("copy.m4a"), kAudioFormatAppleLossless)] {
                var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2]
                settings[format == kAudioFormatLinearPCM ? AVLinearPCMBitDepthKey : AVEncoderBitDepthHintKey] = 16
                let file = try AVAudioFile(forWriting: url, settings: settings)
                try file.write(from: buffer)
            }
            try Data("not an MP3".utf8).write(to: sounds.appendingPathComponent("broken.mp3"))
        }.value
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        let store = AppStore(storageDirectory: root.appendingPathComponent("catalog"), preferences: preferences, startsRefinement: false, watchesLibraries: false)
        store.bootstrap()
        await store.waitUntilStarted()
        store.addFolder(at: sounds)
        await store.waitForLibraryChange()
        await store.waitForIndexing()
        precondition(store.folders.count == 1 && store.folders[0].fileCount == 3,
                     store.lastBackendError ?? "Host-decoding fixture indexing failed")
        let outcomes = await Task.detached { () -> [HostAudioRefinement.Outcome] in
            precondition(HostAudioRefinement.enable(), ifBackendError() ?? "Could not enable host decoding")
            precondition(ws_acoustic_index_pending_v2(-1, 0, ws_refinement_generation()) == 1, "The core should refine only the WAV")
            var outcomes: [HostAudioRefinement.Outcome] = []
            while outcomes.count < 4 {
                let outcome = HostAudioRefinement.step(folderID: -1, expectedGeneration: ws_refinement_generation())
                outcomes.append(outcome)
                if outcome != .resolved { break }
            }
            return outcomes
        }.value
        precondition(outcomes == [.resolved, .resolved, .idle], "Unexpected host-decoding outcomes: \(outcomes)")
        var status = WSAcousticStatus()
        status.struct_size = UInt32(MemoryLayout<WSAcousticStatus>.size)
        precondition(ws_acoustic_status(&status) == 0 && status.indexed_count == 2 &&
                     status.pending_count == 0 && status.failed_count == 1,
                     "Host decoding should fingerprint the M4A and record the broken MP3 once")
        store.searchByExample(url: wav)
        await store.waitForSearch()
        precondition(store.lastBackendError == nil && Set(store.results.map(\.name)) == ["source.wav", "copy.m4a"],
                     store.lastBackendError ?? "The lossless M4A copy did not match its WAV source")
        await store.shutdown()
        print("PASS: host-decoded refinement fingerprints compressed files once and records undecodable ones")
    }

    private static func externalAudioExamples() async throws {
        // Fake-backend checks save synthetic folders; this real catalog owns
        // separate preferences so test order cannot import those folder IDs.
        let suite = "wavesearch-examples-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        // A service-restricted host can expose no installed codecs. Do not hide
        // encoder/decoder errors when CoreAudio does advertise ALAC support.
        var codec = kAudioFormatAppleLossless
        let availability = [kAudioFormatProperty_Encoders, kAudioFormatProperty_Decoders].map { property in
            var size: UInt32 = 0
            let status = AudioFormatGetPropertyInfo(property, UInt32(MemoryLayout.size(ofValue: codec)), &codec, &size)
            return (status: status, count: size / UInt32(MemoryLayout<AudioClassDescription>.size))
        }
        let hasALAC = availability.allSatisfy { $0.status == noErr && $0.count > 0 }
        if !hasALAC {
            let message = "ALAC codecs unavailable (encoder=\(availability[0]), decoder=\(availability[1]))"
            if CommandLine.arguments.contains("--native-codecs") {
                FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
                exit(2)
            }
            print("SKIP: \(message); external-example checks use PCM CAF; use --native-codecs to require ALAC")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-examples-\(UUID().uuidString)")
        let sounds = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: sounds, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = sounds.appendingPathComponent("effect.wav")
        // CAF always uses the host PCM search API, even without installed ALAC
        // codecs. A WAV fallback would only repeat the core's file-search path.
        let external = root.appendingPathComponent("external café 日本語.caf")
        let invalid = root.appendingPathComponent("broken.mp3")
        let linked = root.appendingPathComponent("linked.caf")
        let nonregular = ["directory.wav", "directory.caf", "pipe.wav", "pipe.caf"].map {
            root.appendingPathComponent($0)
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        // A varied signal gives the real fingerprint matcher useful landmarks.
        try await Task.detached {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000)!
            buffer.frameLength = buffer.frameCapacity
            for frame in 0..<Int(buffer.frameLength) {
                let t = Double(frame) / 48000
                let phase = 2 * Double.pi * (180 * t + 900 * t * t)
                let value = Float(0.3 * sin(phase) + 0.2 * sin(phase * 1.71))
                buffer.floatChannelData![0][frame] = value
                buffer.floatChannelData![1][frame] = -value * 0.5
            }
            do {
                let file = try AVAudioFile(forWriting: wav, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16])
                try file.write(from: buffer)
            }
            do {
                let settings: [String: Any] = hasALAC
                    ? [AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 48000,
                       AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16]
                    : [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
                       AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16]
                let file = try AVAudioFile(forWriting: external, settings: settings)
                try file.write(from: buffer)
            }
            let pcm = try ExampleAudio.decode(external, checkCancellation: {})
            precondition(pcm.frames == 144000 && pcm.channels == 2 && pcm.sampleRate == 48000)
            precondition(pcm.samples.count == 288000 && abs(pcm.samples[2000] + pcm.samples[2001] * 2) < 0.0001,
                         "Host decoding lost stereo interleaving")
            var checks = 0
            do {
                _ = try ExampleAudio.decode(external) {
                    checks += 1
                    if checks == 3 { throw CancellationError() }
                }
                preconditionFailure("Decode ignored chunk cancellation")
            } catch is CancellationError {}
            try Data("not an MP3".utf8).write(to: invalid)
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
            for directory in nonregular.prefix(2) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            for pipe in nonregular.suffix(2) {
                precondition(pipe.path.withCString { mkfifo($0, 0o600) } == 0, "Could not create a named-pipe fixture")
            }
        }.value
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        let store = AppStore(storageDirectory: root.appendingPathComponent("catalog"), preferences: preferences, startsRefinement: false, watchesLibraries: false)
        store.bootstrap()
        await store.waitUntilStarted()
        store.addFolder(at: sounds)
        await store.waitForLibraryChange()
        await store.waitForIndexing()
        precondition(store.folders.count == 1 && store.folders[0].fileCount == 1,
                     store.lastBackendError ?? "External-example fixture indexing failed")
        let indexed = await Task.detached { ws_acoustic_index_pending_v2(-1, 0, ws_refinement_generation()) }.value
        precondition(indexed >= 0, "Failed to prepare real acoustic matches")
        // Chooser and dropped files use exactly the same URL request path.
        store.searchByExample(url: wav)
        await store.waitForSearch()
        let expected = store.results.map(\.id)
        precondition(expected.count == 1, store.lastBackendError ?? "WAV example did not match itself")
        store.browseSelects(kind: UInt32(WS_SELECTS_FAVOURITE))
        await store.waitForSearch()
        precondition(store.selectsFilter != nil && store.results.isEmpty)
        precondition(store.acceptSearchExamples([external]))
        await store.waitForSearch()
        precondition(store.isExampleSearch && store.selectsFilter == nil &&
                     store.lastBackendError == nil && store.results.map(\.id) == expected,
                     store.lastBackendError ?? "External example lost acoustic parity without CLAP")
        store.refreshSearch()
        await store.waitForSearch()
        precondition(store.lastBackendError == nil && store.results.map(\.id) == expected,
                     "Refreshing an example search must keep its acoustic matches")
        precondition(store.acceptSearchExamples([linked]))
        await store.waitForSearch()
        precondition(store.lastBackendError == nil && store.results.map(\.id) == expected,
                     "A symlink to a regular audio example should retain native decoding")
        precondition(store.folders[0].fileCount == 1, "External example was imported into the catalog")
        precondition(!store.acceptSearchExamples([wav, external]))
        precondition(store.lastBackendError != nil)
        precondition(!store.acceptSearchExamples([URL(string: "https://example.com/audio.wav")!]))
        for url in nonregular {
            precondition(store.acceptSearchExamples([url]))
            await store.waitForSearch()
            precondition(store.lastBackendError?.contains(url.lastPathComponent) == true && !store.isSearching,
                         "Non-regular examples must fail before opening either decoder")
        }
        store.acceptSearchExamples([invalid])
        await store.waitForSearch()
        precondition(store.lastBackendError?.contains("broken.mp3") == true && !store.isSearching)
        precondition(store.selectedFolderId == nil, "Expected All Libraries for the clear-search check")
        store.search("")
        precondition(!store.isExampleSearch && store.lastBackendError == nil && store.results.isEmpty,
                     "Clearing an example search left its error or results visible")
        store.acceptSearchExamples([invalid])
        store.acceptSearchExamples([external])
        await store.waitForSearch()
        precondition(store.lastBackendError == nil && store.results.map(\.id) == expected,
                     "A superseded example published an obsolete failure")
        store.acceptSearchExamples([external])
        store.search("effect")
        await store.waitForSearch()
        precondition(!store.isExampleSearch && store.lastBackendError == nil && store.results.map(\.id) == expected)

        store.searchByExample(store.results[0])
        await store.waitForSearch()
        precondition(store.lastBackendError == nil && store.results.map(\.id) == expected)
        let moved = sounds.appendingPathComponent("renamed café.wav")
        try await Task.detached { try FileManager.default.moveItem(at: wav, to: moved) }.value
        store.indexFolder(store.folders[0], deep: true)
        await store.waitForIndexing()
        await store.waitForSearch()
        precondition(store.isExampleSearch && store.exampleSourceName == "renamed café" && store.lastBackendError == nil,
                     store.lastBackendError ?? "The indexed search example did not follow its verified rename")
        precondition(store.results.map(\.id) == expected && store.results[0].path == moved.path)
        store.searchByExample(url: wav)
        await store.waitForSearch()
        precondition(store.lastBackendError?.contains("effect.wav") == true,
                     "A chooser URL must continue to refer to the original path")
        await store.shutdown()
        print("PASS: external WAV/\(hasALAC ? "ALAC" : "PCM") CAF examples, model-free acoustic parity, Unicode/symlinks, stereo decode, cancellation, refresh from favourites, clearing and replacing searches, invalid/non-regular drops")
        print("PASS: indexed search example follows a verified rename while chooser URLs remain path-based")
    }

    private static func liveLibrarySmokeTest() async throws {
        preferences.removePersistentDomain(forName: suite)
        await AudioAnalysisRepository.shared.resume()
        BlockingWorkRegistry.hostFiles.resume()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-live-\(UUID().uuidString)")
        let sounds = root.appendingPathComponent("sounds")
        try FileManager.default.createDirectory(at: sounds, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // One valid mono PCM16 sample: enough to exercise real index/count/removal.
        let wav: [UInt8] = [82,73,70,70,38,0,0,0,87,65,86,69,102,109,116,32,
                           16,0,0,0,1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0,
                           100,97,116,97,2,0,0,0,0,0]
        try Data(wav).write(to: sounds.appendingPathComponent("click.wav"))
        let store = AppStore(storageDirectory: root.appendingPathComponent("catalog"),
                             preferences: preferences, startsRefinement: false, watchesLibraries: false)
        store.bootstrap()
        await store.waitUntilStarted()
        precondition(store.isReady, store.lastBackendError ?? "Live open failed")
        store.addFolder(at: sounds)
        await store.waitForLibraryChange()
        await store.waitForIndexing()
        precondition(store.folders.count == 1 && store.folders[0].fileCount == 1,
                     store.lastBackendError ?? "Live indexing failed")
        store.search("click")
        await store.waitForSearch()
        precondition(store.results.count == 1 && !store.isSearching, store.lastBackendError ?? "Live search failed")
        store.selectedFolderId = store.folders[0].id
        store.search("")
        await store.waitForSearch()
        precondition(store.results.count == 1 && !store.isSearching, "Live browse failed")
        let originalFile = store.results[0]
        store.toggleFavourite(originalFile)
        await store.waitForSelects()
        store.clearWaveformCache()
        await store.waitForLibraryChange()
        precondition(store.recoveryError == nil && store.isReady && store.folders[0].fileCount == 1 && store.isFavourite(originalFile),
                     store.recoveryError ?? "Cache deletion altered the catalog or favourites")
        let backup = root.appendingPathComponent("saved.wavesearchbackup")
        let backupReader = Gate()
        let readingDuringBackup = Task {
            await BlockingWorkRegistry.hostFiles.run { backupReader.block() }
        }
        await backupReader.entered.wait()
        store.createBackup(at: backup)
        precondition(store.isLibraryChanging && !store.canModifyLibraries && !FileManager.default.fileExists(atPath: backup.path))
        backupReader.release()
        await store.waitForLibraryChange()
        _ = await readingDuringBackup.value
        precondition(store.recoveryError == nil && FileManager.default.fileExists(atPath: backup.appendingPathComponent("catalog.sqlite").path),
                     store.recoveryError ?? "Backup was not published")
        let moved = root.appendingPathComponent("moved sounds")
        try FileManager.default.moveItem(at: sounds, to: moved)
        store.reconnectFolder(store.folders[0], to: moved)
        await store.waitForLibraryChange()
        store.search("click")
        await store.waitForSearch()
        precondition(store.recoveryError == nil && store.folders[0].path == moved.path && !store.folders[0].isMissing)
        precondition(store.results[0].id == originalFile.id && store.results[0].path == moved.appendingPathComponent("click.wav").path,
                     "Reconnect lost file identity or retained the old path")
        precondition(store.isFavourite(store.results[0]), "Reconnect lost the favourite")
        store.reconnectFolder(store.folders[0], to: root.appendingPathComponent("absent"))
        await store.waitForLibraryChange()
        precondition(store.recoveryError != nil && store.folders[0].path == moved.path, "Failed reconnect replaced the library")
        let invalid = root.appendingPathComponent("invalid.wavesearchbackup")
        try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: invalid.appendingPathComponent("manifest.json"))
        store.restoreBackup(at: invalid)
        await store.waitForLibraryChange()
        precondition(store.recoveryError != nil && store.folders[0].path == moved.path, "Invalid backup changed host state")
        // Exercise bounded metadata storage and physical/source identity changes.
        let metadata = AudioMetadataStore.shared
        var inspected: [SoundFile] = []
        for i in 0..<288 {
            let url = root.appendingPathComponent("metadata-\(i).wav")
            try Data(wav).write(to: url)
            inspected.append(SoundFile(id: i + 1, folderId: 1, path: url.path, name: url.lastPathComponent, durationMs: 0, contentHash: Int64(i + 1)))
        }
        for start in stride(from: 0, to: inspected.count, by: 32) {
            let batch = inspected[start..<min(start + 32, inspected.count)]
            for file in batch { metadata.load(file) }
            while batch.contains(where: { metadata.metadata(for: $0) == nil }) { await Task.yield() }
            precondition(metadata.values.count <= 256, "Metadata cache exceeded capacity")
        }
        precondition(metadata.metadata(for: inspected[0]) == nil, "Old metadata was not evicted")
        let last = inspected.last!
        precondition(metadata.metadata(for: last)?.sampleRate == 8000)
        var changed = wav
        changed[24] = 128; changed[25] = 62 // 16 kHz, with corresponding PCM byte rate.
        changed[28] = 0; changed[29] = 125
        try Data(changed).write(to: last.url)
        // A completion notifies only views of its own path.
        let lastSignal = metadata.signal(for: last.path)
        let otherSignal = metadata.signal(for: inspected[inspected.count - 2].path)
        var lastChanges = 0
        var otherChanges = 0
        let signalSubscriptions = [lastSignal.objectWillChange.sink { lastChanges += 1 },
                                   otherSignal.objectWillChange.sink { otherChanges += 1 }]
        metadata.load(last)
        while metadata.metadata(for: last)?.sampleRate != 16000 { await Task.yield() }
        precondition(lastChanges == 1 && otherChanges == 0, "Metadata completion redrew unrelated rows")
        precondition(metadata.signal(for: last.path) === lastSignal, "Rows of one path did not share a signal")
        _ = signalSubscriptions
        let newIdentity = SoundFile(id: last.id, folderId: last.folderId, path: last.path, name: last.name, durationMs: 1, contentHash: 99999)
        precondition(metadata.metadata(for: newIdentity) == nil, "Metadata crossed source identities")
        metadata.load(newIdentity)
        while metadata.metadata(for: newIdentity) == nil { await Task.yield() }
        precondition(metadata.metadata(for: newIdentity)?.sampleRate == 16000)
        store.removeFolder(store.folders[0])
        await store.waitForLibraryChange()
        precondition(store.folders.isEmpty, store.lastBackendError ?? "Live remove failed")
        store.restoreBackup(at: backup)
        await store.waitForLibraryChange()
        precondition(store.recoveryError == nil && store.folders.count == 1 && store.folders[0].path == sounds.path,
                     store.recoveryError ?? "Restore did not recover the library manifest")
        precondition(store.folders[0].isMissing && store.folders[0].fileCount == 1 && store.isFavourite(originalFile))
        store.search("click")
        await store.waitForSearch()
        precondition(store.results.count == 1 && store.results[0].path == originalFile.path, "Restore lost indexed files")
        store.checkIntegrity()
        await store.waitForLibraryChange()
        precondition(store.recoveryError == nil && store.recoveryStatus?.hasPrefix("Passed") == true)
        await store.waitForStorage()
        store.refreshStorage()
        await store.waitForStorage()
        precondition((store.storageUsage?.indexBytes ?? 0) > 0 && (store.storageUsage?.recoveryBytes ?? 0) > 0,
                     store.storageError ?? "Storage sizes were not reported")
        await store.shutdown()
        let corrupt = Data("not a SQLite database".utf8)
        try corrupt.write(to: store.indexURL)
        let recovering = AppStore(storageDirectory: root.appendingPathComponent("catalog"),
                                  preferences: preferences, startsRefinement: false, watchesLibraries: false)
        recovering.bootstrap()
        await recovering.waitUntilStarted()
        precondition(!recovering.isReady && recovering.canRestoreBackup, "Failed startup hid recovery")
        recovering.restoreBackup(at: invalid)
        await recovering.waitForLibraryChange()
        let afterRejectedRecovery = try Data(contentsOf: store.indexURL)
        precondition(!recovering.isReady && recovering.recoveryError != nil && afterRejectedRecovery == corrupt,
                     "Invalid recovery altered an unopened index")
        try Data(contentsOf: backup.appendingPathComponent("manifest.json"))
            .write(to: invalid.appendingPathComponent("manifest.json"))
        try corrupt.write(to: invalid.appendingPathComponent("catalog.sqlite"))
        recovering.restoreBackup(at: invalid)
        await recovering.waitForLibraryChange()
        let afterRejectedCatalog = try Data(contentsOf: store.indexURL)
        precondition(!recovering.isReady && recovering.recoveryError != nil && afterRejectedCatalog == corrupt,
                     "Invalid SQLite recovery altered an unopened index")
        recovering.restoreBackup(at: backup)
        await recovering.waitForLibraryChange()
        precondition(recovering.isReady && recovering.folders.count == 1 && recovering.folders[0].fileCount == 1,
                     recovering.recoveryError ?? "Unopened index was not recovered")
        let retained = try FileManager.default.contentsOfDirectory(at: recovering.recoveryDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Unopened-Catalog-") }
        precondition(retained.count == 1, "Original corrupt database was not retained")
        let retainedData = try Data(contentsOf: retained[0].appendingPathComponent("index.db"))
        precondition(retainedData == corrupt, "Retained database changed")
        await recovering.shutdown()
        print("PASS: catalog backup/restore, safety copy, moved library identities/favourites, failed recovery preservation, integrity and storage")
    }

    private static func refinementProgressesBeforeWaveformBacklogDrains() async throws {
        let preferenceSuite = "\(suite)-fairness"
        let isolatedPreferences = UserDefaults(suiteName: preferenceSuite)!
        defer { isolatedPreferences.removePersistentDomain(forName: preferenceSuite) }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wavesearch-fairness-\(UUID().uuidString)")
        let sounds = root.appendingPathComponent("sounds")
        try FileManager.default.createDirectory(at: sounds, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A valid one-second effect; repeated sources keep the native fixture small.
        var bytes: [UInt8] = [82,73,70,70,164,62,0,0,87,65,86,69,102,109,116,32,
                             16,0,0,0,1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0,
                             100,97,116,97,128,62,0,0]
        for frame in 0..<8000 {
            let value = Int16(10000 * sin(Double(frame) * (0.15 + Double(frame / 1000) * 0.01)))
            let bits = UInt16(bitPattern: value)
            bytes.append(UInt8(truncatingIfNeeded: bits))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        for file in 0..<8 { try Data(bytes).write(to: sounds.appendingPathComponent("effect-\(file).wav")) }
        let store = AppStore(storageDirectory: root.appendingPathComponent("catalog"), preferences: isolatedPreferences, startsRefinement: false, watchesLibraries: false)
        store.bootstrap()
        await store.waitUntilStarted()
        precondition(store.isReady)
        store.addFolder(at: sounds)
        await store.waitForLibraryChange()
        await store.waitForIndexing()
        precondition(store.folders.count == 1 && store.folders[0].fileCount == 8)

        let coordinator = BackgroundRefinementCoordinator()
        let progressed = Signal(), paused = Signal()
        var playing = false
        var waveformRemaining: Int64 = 0
        var acousticReady: Int64 = 0
        coordinator.start(
            configuration: .init(runtimeLibraryPath: "", modelDirectory: "", semanticThreads: 1),
            stateProvider: {
                .init(mode: .complete, userPaused: false, metadataScanning: false, searching: false,
                      playing: playing, selectedAnalysis: false, thermalConstrained: false,
                      memoryConstrained: false, lowPowerMode: false, onBattery: false,
                      idleSeconds: 31, hasAvailableLibraries: true)
            },
            folderProvider: { store.folders.map { Int32($0.id) } },
            snapshotHandler: { snapshot in
                if snapshot.acousticReady > 0 {
                    waveformRemaining = snapshot.waveformPending
                    acousticReady = snapshot.acousticReady
                    playing = true
                    progressed.fire()
                }
                if snapshot.blocker == .playback { paused.fire() }
            }
        )
        await progressed.wait()
        coordinator.policyDidChange()
        await paused.wait()
        await coordinator.stopAndDrain()
        precondition(waveformRemaining > 0, "Waveform backlog starved acoustic refinement")
        precondition(acousticReady <= Int64(WS_REFINEMENT_STEP_FILES), "Background selection processed more than one acoustic step")
        await store.shutdown()
        print("PASS: acoustic progress during waveform backlog, playback pause, and refinement drain")
    }

    private static func availabilityIsCachedCoalescedAndFresh() async {
        let events = Events(), first = Gate(), second = Gate()
        var backend = fakeBackend(events)
        backend.availability = { folders in
            events.add("probe")
            if events.count("probe") == 1 { first.block() } else { second.block() }
            return folders.map { .init(id: $0.id, path: $0.path, isMissing: $0.path == "/fixture") }
        }
        let store = await makeStore(backend)
        store.bootstrap()
        await store.waitUntilStarted()
        await first.entered.wait()
        for _ in 0..<100 {
            precondition(!store.folders[0].isMissing)
            store.refreshAvailability()
        }
        precondition(events.count("probe") == 1)
        store.folders[0].path = "/replacement"
        first.release()
        await second.entered.wait()
        precondition(!store.folders[0].isMissing, "Stale path observation was applied")
        second.release()
        await store.waitForAvailability()
        precondition(events.count("probe") == 2 && !store.folders[0].isMissing)
        await store.shutdown()
    }
}
