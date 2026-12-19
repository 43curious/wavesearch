import Foundation
import WaveSearchKit

nonisolated enum RefinementMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case fastOnly
    case balanced
    case complete

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fastOnly: String(localized: "Fast only")
        case .balanced: String(localized: "Balanced")
        case .complete: String(localized: "Complete")
        }
    }

    var summary: String {
        switch self {
        case .fastOnly:
            String(localized: "Metadata and lexical search only. Selected sounds still receive exact waveform and loudness analysis on demand.")
        case .balanced:
            String(localized: "Refines while the Mac is idle and on AC power. Pauses immediately for playback, search, scans, or system pressure.")
        case .complete:
            String(localized: "Drains every available refinement queue, while still yielding to foreground work and system pressure.")
        }
    }
}

nonisolated enum RefinementQueue: String, Sendable {
    case waveform
    case acoustic
    case semantic

    var coreQueue: UInt32 {
        switch self {
        case .waveform: WS_REFINEMENT_QUEUE_WAVEFORM
        case .acoustic: WS_REFINEMENT_QUEUE_ACOUSTIC
        case .semantic: WS_REFINEMENT_QUEUE_SEMANTIC
        }
    }

    var title: String {
        switch self {
        case .waveform: String(localized: "waveforms")
        case .acoustic: String(localized: "acoustic fingerprints")
        case .semantic: String(localized: "semantic embeddings")
        }
    }
}

nonisolated final class RefinementSchedule {
    private let handle = ws_refinement_schedule_create_v1()
    private var folderOffsets: [RefinementQueue: Int] = [:]

    deinit { ws_refinement_schedule_destroy_v1(handle) }

    static func monotonicMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }

    func next(waveform: Bool, acoustic: Bool, semantic: Bool, nowMs: Int64 = RefinementSchedule.monotonicMs()) -> RefinementQueue? {
        let ready = (waveform ? RefinementQueue.waveform.coreQueue : 0)
            | (acoustic ? RefinementQueue.acoustic.coreQueue : 0)
            | (semantic ? RefinementQueue.semantic.coreQueue : 0)
        switch ws_refinement_schedule_next_v1(handle, ready, nowMs) {
        case WS_REFINEMENT_QUEUE_WAVEFORM: return .waveform
        case WS_REFINEMENT_QUEUE_ACOUSTIC: return .acoustic
        case WS_REFINEMENT_QUEUE_SEMANTIC: return .semantic
        default: return nil
        }
    }

    func deferQueue(_ queue: RefinementQueue, forSeconds seconds: Double, nowMs: Int64 = RefinementSchedule.monotonicMs()) {
        ws_refinement_schedule_defer_v1(handle, queue.coreQueue, nowMs + Int64(seconds * 1000))
    }

    func deferredQueues(nowMs: Int64 = RefinementSchedule.monotonicMs()) -> Set<RefinementQueue> {
        let mask = ws_refinement_schedule_deferred_mask_v1(handle, nowMs)
        var result: Set<RefinementQueue> = []
        if mask & WS_REFINEMENT_QUEUE_WAVEFORM != 0 { result.insert(.waveform) }
        if mask & WS_REFINEMENT_QUEUE_ACOUSTIC != 0 { result.insert(.acoustic) }
        if mask & WS_REFINEMENT_QUEUE_SEMANTIC != 0 { result.insert(.semantic) }
        return result
    }

    func isDeferred(_ queue: RefinementQueue, nowMs: Int64 = RefinementSchedule.monotonicMs()) -> Bool {
        (ws_refinement_schedule_deferred_mask_v1(handle, nowMs) & queue.coreQueue) != 0
    }

    func resetDeferrals(_ queue: RefinementQueue? = nil) {
        ws_refinement_schedule_reset_v1(handle, queue?.coreQueue ?? 0)
    }

    /// Each producer visits every available folder independently.
    func nextFolder(for queue: RefinementQueue, from folders: [Int32]) -> Int32? {
        guard !folders.isEmpty else { return nil }
        let offset = folderOffsets[queue, default: 0] % folders.count
        folderOffsets[queue] = (offset + 1) % folders.count
        return folders[offset]
    }
}

nonisolated enum RefinementBlocker: Equatable, Sendable {
    case fastOnly
    case userPaused
    case metadataScan
    case search
    case playback
    case selectedAnalysis
    case thermalPressure
    case memoryPressure
    case lowPowerMode
    case batteryPower
    case waitingForIdle(secondsRemaining: Int)
    case noAvailableLibraries
    case missingLibrary
    case semanticProviderUnavailable

    var message: String {
        switch self {
        case .fastOnly: String(localized: "Background refinement is disabled in Fast only mode")
        case .userPaused: String(localized: "Background refinement is paused")
        case .metadataScan: String(localized: "Waiting for the metadata scan to finish")
        case .search: String(localized: "Paused for search")
        case .playback: String(localized: "Paused for playback")
        case .selectedAnalysis: String(localized: "Paused for selected waveform analysis")
        case .thermalPressure: String(localized: "Waiting for the Mac to cool down")
        case .memoryPressure: String(localized: "Waiting for memory pressure to clear")
        case .lowPowerMode: String(localized: "Waiting for Low Power Mode to turn off")
        case .batteryPower: String(localized: "Balanced mode waits for AC power")
        case .waitingForIdle(let seconds): String(localized: "Waiting for about \(seconds)s of idle time")
        case .noAvailableLibraries: String(localized: "Waiting for an available library")
        case .missingLibrary: String(localized: "Waiting for a library drive")
        case .semanticProviderUnavailable: String(localized: "Optional semantic model is unavailable")
        }
    }
}

nonisolated struct RefinementPolicyInput: Sendable {
    var mode: RefinementMode
    var userPaused: Bool
    var metadataScanning: Bool
    var searching: Bool
    var playing: Bool
    var selectedAnalysis: Bool
    var thermalConstrained: Bool
    var memoryConstrained: Bool
    var lowPowerMode: Bool
    var onBattery: Bool
    var idleSeconds: TimeInterval
    var hasAvailableLibraries: Bool
}

nonisolated enum RefinementPolicy {
    static func blocker(for input: RefinementPolicyInput) -> RefinementBlocker? {
        var rawInput = WSRefinementPolicyInput()
        rawInput.struct_size = UInt32(MemoryLayout<WSRefinementPolicyInput>.size)
        rawInput.version = UInt32(WS_REFINEMENT_POLICY_VERSION)
        rawInput.mode = switch input.mode {
        case .fastOnly: UInt32(WS_REFINEMENT_MODE_FAST_ONLY)
        case .balanced: UInt32(WS_REFINEMENT_MODE_BALANCED)
        case .complete: UInt32(WS_REFINEMENT_MODE_COMPLETE)
        }
        var flags: UInt32 = 0
        if input.userPaused { flags |= UInt32(WS_REFINEMENT_FLAG_USER_PAUSED) }
        if input.metadataScanning { flags |= UInt32(WS_REFINEMENT_FLAG_METADATA_SCANNING) }
        if input.searching { flags |= UInt32(WS_REFINEMENT_FLAG_SEARCHING) }
        if input.playing { flags |= UInt32(WS_REFINEMENT_FLAG_PLAYING) }
        if input.selectedAnalysis { flags |= UInt32(WS_REFINEMENT_FLAG_SELECTED_ANALYSIS) }
        if input.thermalConstrained { flags |= UInt32(WS_REFINEMENT_FLAG_THERMAL_CONSTRAINED) }
        if input.memoryConstrained { flags |= UInt32(WS_REFINEMENT_FLAG_MEMORY_CONSTRAINED) }
        if input.lowPowerMode { flags |= UInt32(WS_REFINEMENT_FLAG_LOW_POWER_MODE) }
        if input.onBattery { flags |= UInt32(WS_REFINEMENT_FLAG_ON_BATTERY) }
        if input.hasAvailableLibraries { flags |= UInt32(WS_REFINEMENT_FLAG_HAS_AVAILABLE_LIBRARY) }
        rawInput.flags = flags
        rawInput.idle_seconds = input.idleSeconds

        var decision = WSRefinementPolicyDecision()
        decision.struct_size = UInt32(MemoryLayout<WSRefinementPolicyDecision>.size)
        guard ws_refinement_policy_evaluate_v1(&rawInput, &decision) == 0 else { return .fastOnly }
        switch decision.blocker {
        case UInt32(WS_REFINEMENT_BLOCKER_NONE): return nil
        case UInt32(WS_REFINEMENT_BLOCKER_FAST_ONLY): return .fastOnly
        case UInt32(WS_REFINEMENT_BLOCKER_USER_PAUSED): return .userPaused
        case UInt32(WS_REFINEMENT_BLOCKER_METADATA_SCAN): return .metadataScan
        case UInt32(WS_REFINEMENT_BLOCKER_SEARCH): return .search
        case UInt32(WS_REFINEMENT_BLOCKER_PLAYBACK): return .playback
        case UInt32(WS_REFINEMENT_BLOCKER_SELECTED_ANALYSIS): return .selectedAnalysis
        case UInt32(WS_REFINEMENT_BLOCKER_THERMAL_PRESSURE): return .thermalPressure
        case UInt32(WS_REFINEMENT_BLOCKER_MEMORY_PRESSURE): return .memoryPressure
        case UInt32(WS_REFINEMENT_BLOCKER_LOW_POWER_MODE): return .lowPowerMode
        case UInt32(WS_REFINEMENT_BLOCKER_BATTERY_POWER): return .batteryPower
        case UInt32(WS_REFINEMENT_BLOCKER_WAITING_FOR_IDLE):
            return .waitingForIdle(secondsRemaining: Int(decision.idle_seconds_remaining))
        case UInt32(WS_REFINEMENT_BLOCKER_NO_LIBRARIES): return .noAvailableLibraries
        default: return nil
        }
    }
}

nonisolated struct RefinementSnapshot: Sendable, Equatable {
    var mode: RefinementMode
    var activeQueue: RefinementQueue?
    var blocker: RefinementBlocker?
    var waveformReady: Int64 = 0
    var waveformPending: Int64 = 0
    var acousticReady: Int64 = 0
    var acousticPending: Int64 = 0
    var acousticFailed: Int64 = 0
    var semanticReady: Int64 = 0
    var semanticPending: Int64 = 0
    var semanticFailed: Int64 = 0
    var semanticAvailable: Bool = true
    var semanticConfigured: Bool = false
    var semanticProviderError: String?
    var lastError: String?
    var estimates: [RefinementQueue: RefinementEstimate] = [:]
    var deferredQueues: Set<RefinementQueue> = []

    /// A remaining-time estimate, or nil when nothing is pending or the queue is not running.
    func estimate(for queue: RefinementQueue) -> String? {
        let pending = pending(queue)
        guard pending > 0, mode != .fastOnly, blocker == nil, !deferredQueues.contains(queue),
              queue != .semantic || semanticAvailable else { return nil }
        guard let estimate = estimates[queue] else { return String(localized: "Learning processing speed…") }
        return estimate.detail(pending: pending)
    }

    private func pending(_ queue: RefinementQueue) -> Int64 {
        switch queue {
        case .waveform: waveformPending
        case .acoustic: acousticPending
        case .semantic: semanticPending
        }
    }

    var hasPendingWork: Bool { waveformPending + acousticPending + semanticPending > 0 }
    var isWorking: Bool { activeQueue != nil }

    var phase: String {
        if let activeQueue { return String(localized: "Refining \(activeQueue.title)") }
        if let blocker { return blocker.message }
        if hasPendingWork { return String(localized: "Refinement ready to continue") }
        return semanticAvailable ? String(localized: "Fully refined") : String(localized: "Available refinement complete")
    }

    var detail: String {
        if mode == .fastOnly {
            return String(localized: "Fast metadata and lexical search are ready. Selected sounds are still analyzed on demand.")
        }
        if let blocker { return blocker.message }
        if let activeQueue {
            return String(localized: "Search is ready · processing one \(activeQueue.title) item at a time")
        }
        if hasPendingWork {
            return String(localized: "Search is ready · background work will resume when policy allows")
        }
        return semanticAvailable
            ? String(localized: "Fast search, acoustic families, waveforms, and semantic search are ready")
            : String(localized: "Fast search, acoustic families, and waveforms are ready; install CLAP for semantic refinement")
    }
}

/// The core's bounded session-only window of completed steps. Pauses,
/// cancelled work and empty polls never enter it; each producer learns its own
/// cost. Not thread-safe: use it from one isolation domain.
nonisolated final class RefinementEstimator {
    private let handle = ws_refinement_estimator_create()

    deinit { ws_refinement_estimator_destroy(handle) }

    func record(_ queue: RefinementQueue, items: Int64, seconds: Double) {
        ws_refinement_estimator_record(handle, queue.coreQueue, items, seconds)
    }

    var estimates: [RefinementQueue: RefinementEstimate] {
        var result: [RefinementQueue: RefinementEstimate] = [:]
        for queue in [RefinementQueue.waveform, .acoustic, .semantic] {
            var secondsPerItem = 0.0
            if ws_refinement_estimator_seconds_per_item(handle, queue.coreQueue, &secondsPerItem) == 1 {
                result[queue] = RefinementEstimate(secondsPerItem: secondsPerItem)
            }
        }
        return result
    }
}

nonisolated struct RefinementEstimate: Sendable, Equatable {
    let secondsPerItem: Double

    func detail(pending: Int64) -> String {
        let minutes = secondsPerItem * Double(pending) / 60
        let duration: String
        if minutes < 1 { duration = String(localized: "less than 1 min") }
        else if minutes < 10 { duration = String(localized: "about \(Int(ceil(minutes))) min") }
        else if minutes < 60 { duration = String(localized: "about \(Int(ceil(minutes / 5)) * 5) min") }
        else { duration = String(localized: "about \((minutes / 60).formatted(.number.precision(.fractionLength(1)))) hr") }
        let rate = (60 / secondsPerItem).formatted(.number.precision(.fractionLength(1)))
        return String(localized: "\(rate) items/min · \(duration) active processing")
    }
}
