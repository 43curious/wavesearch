import Foundation
import OSLog
import WaveSearchKit

actor AudioAnalysisRepository {
    static let shared = AudioAnalysisRepository()

    private var memory: [String: WaveformData] = [:]
    private var order: [String] = []

    private struct InFlightExact {
        let task: Task<ExactWaveformAnalysis, Error>
        var background: Bool
        var consumers: Set<UUID>
    }

    private var inFlight: [String: InFlightExact] = [:]
    private let memoryLimit = 8
    private let admissionGate = WorkAdmissionGate()

    nonisolated func analysisStages(for file: SoundFile) -> AsyncThrowingStream<WaveformData, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.produceStages(for: file, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func backfillUniversal(for file: SoundFile) async throws {
        guard admissionGate.admit() else { throw CancellationError() }
        defer { admissionGate.release() }

        let (signature, cached) = try await runTrackedDetached(priority: .utility) {
            let signature = try Self.captureSignature(file)
            return (signature, Self.loadTier(in: [.universal], fileID: file.id, signature: signature))
        }
        try Task.checkCancellation()
        if cached != nil { return }
        let exact = try await sharedExactAnalysis(
            file: file,
            signature: signature,
            purpose: .backgroundUniversal,
            priority: .background
        )
        try Task.checkCancellation()
        try await persist(exact, fileID: file.id)
    }

    /// Cancels background universal passes and waits for their decoders to
    /// unwind. A 512-bucket pass cannot be promoted into selected 4096 detail
    /// after samples have been consumed, so foreground selection calls this.
    func cancelBackgroundAnalysis() async {
        guard admissionGate.admit() else { return }
        defer { admissionGate.release() }

        let work = inFlight.compactMap { key, value in
            value.background ? (key, value.task) : nil
        }
        for (_, task) in work { task.cancel() }
        for (_, task) in work { _ = try? await task.value }
        for (key, _) in work where inFlight[key]?.background == true {
            inFlight.removeValue(forKey: key)
        }
    }

    func suspendAndDrain() async {
        await cancelBackgroundAnalysis()
        admissionGate.suspend()
        await admissionGate.suspendAndDrain()
    }

    func resume() {
        admissionGate.resume()
    }

    func clearMemory() {
        memory.removeAll()
        order.removeAll()
    }

    func invalidate(path: String) {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        for key in memory.keys where key.hasSuffix("|\(standardized)") { memory.removeValue(forKey: key) }
        order.removeAll { $0.hasSuffix("|\(standardized)") }
    }

    private func produceStages(
        for file: SoundFile,
        continuation: AsyncThrowingStream<WaveformData, Error>.Continuation
    ) async {
        guard admissionGate.admit() else {
            continuation.finish(throwing: CancellationError())
            return
        }
        defer { admissionGate.release() }
        do {
            let signature = try await runTrackedDetached(priority: .utility) { try Self.captureSignature(file) }
            try Task.checkCancellation()
            let key = cacheKey(file: file, signature: signature)
            if let cached = memory[key], cached.signature == signature {
                touchMemory(key)
                continuation.yield(cached)
                continuation.finish()
                return
            }

            let cached = try await runTrackedDetached(priority: .utility) {
                Self.loadTier(in: [.detailed, .universal], fileID: file.id, signature: signature)
            }
            try Task.checkCancellation()
            switch cached {
            case let (.detailed, detailed)?:
                WaveformSignposts.event("DetailedCacheHit", fileID: file.id)
                insertMemory(detailed, key: key)
                continuation.yield(detailed)
                continuation.finish()
                launchTrackedDetached(priority: .utility) {
                    _ = ws_waveform_tier_touch(Int32(file.id), PersistentWaveformTier.detailed.rawValue)
                }
                return
            case let (.universal, universal)?:
                WaveformSignposts.event("UniversalCacheHit", fileID: file.id)
                continuation.yield(universal)
                try Task.checkCancellation()
            case nil:
                // Short sources publish an exact envelope here; loudness follows.
                let previewInterval = WaveformSignposts.begin("SparsePreview", fileID: file.id)
                let preview = try await runTrackedDetached(priority: .userInitiated) {
                    try AudioAnalyzer.preview(file: file, signature: signature)
                }
                try Task.checkCancellation()
                WaveformSignposts.end("SparsePreview", id: previewInterval, fileID: file.id)
                continuation.yield(preview)
            }

            let exact = try await sharedExactAnalysis(
                file: file,
                signature: signature,
                purpose: .selectedLoudnessComplete,
                priority: .userInitiated
            )
            try Task.checkCancellation()
            try await persist(exact, fileID: file.id)
            insertMemory(exact.waveform, key: key)
            continuation.yield(exact.waveform)
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: CancellationError())
        } catch {
            continuation.finish(throwing: error)
        }
    }

    /// Captures source identity and refreshes unknown legacy catalog identity.
    private nonisolated static func captureSignature(_ file: SoundFile) throws -> WaveformSourceSignature {
        let captured = try WaveformSourceSignature.capture(file, analyzerVersion: AudioAnalyzer.version)
        guard ws_waveform_identity_refresh(
            Int32(file.id),
            captured.contentHash,
            captured.fileSize,
            captured.modificationNanoseconds
        ) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        return captured
    }

    private func sharedExactAnalysis(
        file: SoundFile,
        signature: WaveformSourceSignature,
        purpose: ExactAnalysisPurpose,
        priority: TaskPriority
    ) async throws -> ExactWaveformAnalysis {
        guard admissionGate.admit() else { throw CancellationError() }
        defer { admissionGate.release() }

        let key = "\(cacheKey(file: file, signature: signature))#\(purpose)"
        let consumer = UUID()
        let task: Task<ExactWaveformAnalysis, Error>
        let interval: OSSignpostID?
        if var existing = inFlight[key] {
            WaveformSignposts.event("JoinInFlight", fileID: file.id)
            existing.consumers.insert(consumer)
            inFlight[key] = existing
            task = existing.task
            interval = nil
        } else {
            let newInterval = WaveformSignposts.begin("ExactAndLUFS", fileID: file.id)
            task = Task.detached(priority: priority) {
                try AudioAnalyzer.exact(file: file, signature: signature, purpose: purpose)
            }
            inFlight[key] = .init(task: task, background: priority == .background, consumers: [consumer])
            interval = newInterval
        }

        return try await withTaskCancellationHandler {
            defer {
                if let interval { WaveformSignposts.end("ExactAndLUFS", id: interval, fileID: file.id) }
                releaseExactConsumer(key: key, consumer: consumer, cancelIfEmpty: false)
            }
            return try await task.value
        } onCancel: {
            Task { await self.releaseExactConsumer(key: key, consumer: consumer, cancelIfEmpty: true) }
        }
    }

    private func runTrackedDetached<Value: Sendable>(
        priority: TaskPriority,
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        guard !Task.isCancelled, admissionGate.admit() else { throw CancellationError() }
        let task = Task.detached(priority: priority) {
            try operation()
        }
        defer { admissionGate.release() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func launchTrackedDetached(
        priority: TaskPriority,
        _ operation: @escaping @Sendable () -> Void
    ) {
        guard !Task.isCancelled, admissionGate.admit() else { return }
        let gate = admissionGate
        Task.detached(priority: priority) {
            defer { gate.release() }
            operation()
        }
    }

    private func releaseExactConsumer(key: String, consumer: UUID, cancelIfEmpty: Bool) {
        guard var flight = inFlight[key] else { return }
        flight.consumers.remove(consumer)
        if flight.consumers.isEmpty {
            if cancelIfEmpty { flight.task.cancel() }
            inFlight.removeValue(forKey: key)
        } else {
            inFlight[key] = flight
        }
    }

    /// Returns the first stored tier in `tiers` that decodes for `signature`.
    private nonisolated static func loadTier(
        in tiers: [PersistentWaveformTier],
        fileID: Int,
        signature: WaveformSourceSignature
    ) -> (PersistentWaveformTier, WaveformData)? {
        for tier in tiers {
            let size = ws_waveform_tier_size(Int32(fileID), tier.rawValue)
            guard size > 0, size <= 4 * 1024 * 1024 else { continue }
            var data = Data(count: Int(size))
            let loaded = data.withUnsafeMutableBytes { raw in
                ws_waveform_tier_load(
                    Int32(fileID),
                    tier.rawValue,
                    raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    UInt64(raw.count)
                )
            }
            if loaded == size,
               let (decodedTier, waveform) = try? AudioAnalyzer.decodeTier(data, standardizedPath: signature.standardizedPath),
               decodedTier == tier, waveform.signature == signature {
                return (tier, waveform)
            }
        }
        return nil
    }

    private func persist(_ exact: ExactWaveformAnalysis, fileID: Int) async throws {
        guard let tiers = exact.tiers else { throw CocoaError(.fileWriteInvalidFileName) }
        let identity = exact.waveform.signature
        let interval = WaveformSignposts.begin("TierStore", fileID: fileID)
        let result = try await runTrackedDetached(priority: .utility) {
            tiers.universal.withUnsafeBytes { universal in
                (tiers.detailed ?? Data()).withUnsafeBytes { detailed in
                    ws_waveform_tiers_store(
                        Int32(fileID),
                        identity.contentHash,
                        identity.fileSize,
                        identity.modificationNanoseconds,
                        AudioAnalyzer.codecVersion,
                        universal.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt64(universal.count),
                        tiers.detailed == nil ? nil : detailed.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt64(detailed.count)
                    )
                }
            }
        }
        guard result == 0 else { throw CocoaError(.fileWriteUnknown) }
        WaveformSignposts.end("TierStore", id: interval, fileID: fileID)
    }

    private func cacheKey(file: SoundFile, signature: WaveformSourceSignature) -> String {
        "\(file.id):\(signature.contentHash):\(signature.fileSize):\(signature.modificationNanoseconds)|\(signature.standardizedPath)"
    }

    private func insertMemory(_ value: WaveformData, key: String) {
        memory[key] = value
        touchMemory(key)
        while order.count > memoryLimit { memory.removeValue(forKey: order.removeFirst()) }
    }

    private func touchMemory(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}

private nonisolated final class WorkAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var accepting = true
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func admit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        active += 1
        return true
    }

    func release() {
        let waitersToResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        precondition(active > 0, "Release without admission")
        active -= 1
        if active == 0, !waiters.isEmpty {
            waitersToResume = waiters
            waiters.removeAll()
        } else {
            waitersToResume = []
        }
        lock.unlock()
        for waiter in waitersToResume { waiter.resume() }
    }

    func suspend() {
        lock.lock()
        accepting = false
        lock.unlock()
    }

    func suspendAndDrain() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            accepting = false
            if active == 0 {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func resume() {
        lock.lock()
        precondition(active == 0, "Drain repository work before resuming")
        accepting = true
        lock.unlock()
    }
}
