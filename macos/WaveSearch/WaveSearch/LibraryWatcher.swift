import Foundation
import CoreServices

nonisolated struct LibraryWatchEvent: Sendable {
    var paths: [String] = []
    var requiresFullScan = false
    /// Paths reported only as directories (not also as a file or link).
    var directories: Set<String> = []
}

/// What a library needs rescanned: everything, or only these directories
/// (relative to its root) whose entries changed.
nonisolated enum LibraryRescan: Equatable, Sendable {
    case full
    case subtrees(Set<String>)

    /// Beyond this many directories one complete walk is simpler and cheaper.
    static let maxSubtrees = 64

    func merged(with other: LibraryRescan) -> LibraryRescan {
        guard case .subtrees(let mine) = self, case .subtrees(let theirs) = other else { return .full }
        let union = mine.union(theirs)
        return union.count > Self.maxSubtrees ? .full : .subtrees(union)
    }

    /// The directory to rescan for a changed path: a changed directory
    /// itself (created, removed or renamed), otherwise the directory
    /// containing the path. Root-level files and the root need a complete walk.
    static func containing(_ path: String, root: String, isDirectory: Bool = false) -> LibraryRescan? {
        guard path == root || path.hasPrefix(root + "/") else { return nil }
        let relative = path.dropFirst(root.count).drop { $0 == "/" }
        let end = isDirectory ? relative.endIndex : relative.lastIndex(of: "/")
        guard let end, end > relative.startIndex else { return .full }
        let directory = String(relative[..<end])
        // Shared tags, which hold no sounds.
        if directory == ".wavesearch" || directory.hasPrefix(".wavesearch/") { return nil }
        let parts = directory.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return .full }
        return .subtrees([directory])
    }
}

/// The stop closure drains the native callback queue before returning.
struct LibraryWatchSource {
    var start: ([String], @escaping @Sendable (LibraryWatchEvent) -> Void) -> (() -> Void)?

    static let live = LibraryWatchSource { paths, receive in
        guard let source = NativeLibraryWatcher(paths: paths, receive: receive) else { return nil }
        return { source.stop() }
    }
}

nonisolated private final class WatchCallback: Sendable {
    let receive: @Sendable (LibraryWatchEvent) -> Void
    init(_ receive: @escaping @Sendable (LibraryWatchEvent) -> Void) { self.receive = receive }
}

@MainActor
private final class NativeLibraryWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "WaveSearch.LibraryEvents", qos: .utility)
    private let callback: WatchCallback

    init?(paths: [String], receive: @escaping @Sendable (LibraryWatchEvent) -> Void) {
        callback = WatchCallback(receive)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<WatchCallback>.fromOpaque(info).retain()
                return info
            }, release: { info in
                guard let info else { return }
                Unmanaged<WatchCallback>.fromOpaque(info).release()
            }, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
        stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let callback = Unmanaged<WatchCallback>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(rawPaths, to: NSArray.self)
            let recovery = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            let item = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsFile
                | kFSEventStreamEventFlagItemIsSymlink | kFSEventStreamEventFlagItemIsHardlink)
            var event = LibraryWatchEvent(requiresFullScan: count > 4096)
            for index in 0..<min(count, 4096) {
                if flags[index] & recovery != 0 { event.requiresFullScan = true }
                guard let path = paths[index] as? String else { event.requiresFullScan = true; continue }
                event.paths.append(path)
                if flags[index] & item == UInt32(kFSEventStreamEventFlagItemIsDir) { event.directories.insert(path) }
            }
            if event.requiresFullScan || !event.paths.isEmpty { callback.receive(event) }
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, FSEventStreamCreateFlags(flags))
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            queue.sync {}
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        queue.sync {} // Callback only copies events and enqueues a MainActor task.
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

/// FSEvents are invalidation hints. Coalesce by library, then reconcile one
/// root at a time through the core's bounded, atomic staging path: only the
/// changed directories when events name them, otherwise the complete root.
/// No idle timer.
@MainActor
final class LibraryWatchCoordinator {
    private let source: LibraryWatchSource
    private let delay: Duration
    private let reconcile: (Int, LibraryRescan) -> Bool
    private var roots: [Int: String] = [:]
    private var pending: [Int: LibraryRescan] = [:]
    private var retryAt: [Int: ContinuousClock.Instant] = [:]
    private var task: Task<Void, Never>?
    private var wakeAt: ContinuousClock.Instant?
    private var stopSource: (() -> Void)?
    private var generation: UInt64 = 0
    private var delivering = false
    private var lastServed: Int?
    private(set) var isWatching = false

    init(source: LibraryWatchSource? = nil, delay: Duration = .seconds(2), reconcile: @escaping (Int, LibraryRescan) -> Bool) {
        self.source = source ?? .live
        self.delay = delay
        self.reconcile = reconcile
    }

    func update(_ folders: [LibraryFolder]) {
        let available = Dictionary(folders.filter { !$0.isMissing }.map {
            ($0.id, URL(fileURLWithPath: $0.path).standardizedFileURL.path)
        }, uniquingKeysWith: { first, _ in first })
        guard roots != available else { return }
        stop()
        roots = available
        guard !roots.isEmpty else { return }
        let generation = generation
        let watchedRoots = roots
        stopSource = source.start(Array(Set(roots.values)).sorted()) { [weak self] event in
            // Native callbacks map even large batches off-main. Only library IDs
            // and at most `maxSubtrees` directories each cross to the UI actor.
            let affected = Self.affectedRoots(event, roots: watchedRoots)
            guard !affected.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.mark(affected)
            }
        }
        isWatching = stopSource != nil
        // Starting a stream at "now" cannot recover application downtime.
        requestFullReconciliation()
    }

    func receive(_ event: LibraryWatchEvent) {
        mark(Self.affectedRoots(event, roots: roots))
    }

    /// Requeues work, e.g. a scan deferred for foreground activity.
    func mark(_ affected: [Int: LibraryRescan]) {
        for (id, rescan) in affected where roots[id] != nil {
            pending[id] = pending[id].map { $0.merged(with: rescan) } ?? rescan
        }
        wake()
    }

    nonisolated private static func affectedRoots(_ event: LibraryWatchEvent, roots: [Int: String]) -> [Int: LibraryRescan] {
        let everything = roots.mapValues { _ in LibraryRescan.full }
        if event.requiresFullScan { return everything }
        var affected: [Int: LibraryRescan] = [:]
        for path in event.paths {
            let matching = roots.compactMap { id, root in
                LibraryRescan.containing(path, root: root, isDirectory: event.directories.contains(path)).map { (id, $0) }
            }
            // A stream may report a resolved alias or parent/root event.
            if matching.isEmpty { return everything }
            for (id, rescan) in matching {
                affected[id] = affected[id].map { $0.merged(with: rescan) } ?? rescan
            }
        }
        return affected
    }

    func requestFullReconciliation() {
        mark(roots.mapValues { _ in .full })
    }

    /// A failed scan retries the complete root: its partial hints may be stale.
    func retry(_ id: Int) {
        guard roots[id] != nil else { return }
        pending[id] = .full
        retryAt[id] = .now.advanced(by: .seconds(30))
        wake()
    }

    func discard(_ id: Int) {
        pending.removeValue(forKey: id)
        retryAt.removeValue(forKey: id)
    }

    /// Call when foreground work or a scan finishes. Busy admission leaves dirty
    /// roots queued without polling until the host signals another opportunity.
    func wake() {
        guard !pending.isEmpty, !delivering else { return }
        let now = ContinuousClock.now
        let wait = pending.keys.map { id in retryAt[id].map { now.duration(to: $0) } ?? .zero }.min() ?? .zero
        let deadline = now.advanced(by: max(delay, wait))
        // A healthy root can become ready before an outstanding retry timer.
        // Keep earlier wakes intact so repeated events cannot postpone service.
        if let wakeAt, wakeAt <= deadline { return }
        task?.cancel()
        wakeAt = deadline
        let generation = generation
        task = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.generation == generation, self.wakeAt == deadline else { return }
            self.task = nil
            self.wakeAt = nil
            self.delivering = true
            let ready = self.pending.keys.sorted().filter { self.retryAt[$0].map { $0 <= .now } ?? true }
            var admitted = false
            let next = ready.first { $0 > (self.lastServed ?? Int.min) } ?? ready.first
            if let id = next, let rescan = self.pending[id], self.reconcile(id, rescan) {
                self.discard(id)
                self.lastServed = id
                admitted = true
            }
            self.delivering = false
            if admitted || ready.isEmpty { self.wake() }
        }
    }

    func stop() {
        generation &+= 1
        task?.cancel()
        task = nil
        wakeAt = nil
        stopSource?()
        stopSource = nil
        isWatching = false
        roots.removeAll()
        pending.removeAll()
        retryAt.removeAll()
    }
}
