import Foundation

@main
enum RefinementPolicyCheck {
    static func main() {
        var input = RefinementPolicyInput(
            mode: .balanced,
            userPaused: false,
            metadataScanning: false,
            searching: false,
            playing: false,
            selectedAnalysis: false,
            thermalConstrained: false,
            memoryConstrained: false,
            lowPowerMode: false,
            onBattery: false,
            idleSeconds: 31,
            hasAvailableLibraries: true
        )
        precondition(RefinementPolicy.blocker(for: input) == nil)

        input.mode = .fastOnly
        precondition(RefinementPolicy.blocker(for: input) == .fastOnly)
        input.mode = .balanced
        input.idleSeconds = 5
        precondition(RefinementPolicy.blocker(for: input) == .waitingForIdle(secondsRemaining: 25))
        input.idleSeconds = 31
        input.onBattery = true
        precondition(RefinementPolicy.blocker(for: input) == .batteryPower)
        input.mode = .complete
        precondition(RefinementPolicy.blocker(for: input) == nil)
        input.lowPowerMode = true
        precondition(RefinementPolicy.blocker(for: input) == nil)
        input.lowPowerMode = false
        input.playing = true
        precondition(RefinementPolicy.blocker(for: input) == .playback)
        input.playing = false
        input.memoryConstrained = true
        precondition(RefinementPolicy.blocker(for: input) == .memoryPressure)
        input.memoryConstrained = false
        input.metadataScanning = true
        precondition(RefinementPolicy.blocker(for: input) == .metadataScan)
        input.metadataScanning = false
        input.hasAvailableLibraries = false
        precondition(RefinementPolicy.blocker(for: input) == .noAvailableLibraries)
        input.hasAvailableLibraries = true
        input.userPaused = true
        precondition(RefinementPolicy.blocker(for: input) == .userPaused)

        let invalid = RefinementMode(rawValue: "not-a-mode") ?? .balanced
        precondition(invalid == .balanced)
        let schedule = RefinementSchedule()
        let folders: [Int32] = [10, 20]
        var visited: [RefinementQueue: [Int32]] = [:]
        // Interleaving producers must not partition two folders between them.
        for _ in 0..<3 {
            for queue: RefinementQueue in [.acoustic, .semantic] {
                visited[queue, default: []].append(schedule.nextFolder(for: queue, from: folders)!)
            }
        }
        precondition(visited[.acoustic] == [10, 20, 10])
        precondition(visited[.semantic] == [10, 20, 10])
        precondition(schedule.nextFolder(for: .acoustic, from: []) == nil)
        precondition(schedule.nextFolder(for: .acoustic, from: [30]) == 30)
        // Exercise the actual C bridge with one unavailable optional producer.
        var acousticTurns = 0
        for _ in 0..<12 {
            let queue = schedule.next(waveform: true, acoustic: true, semantic: false, nowMs: 1_000)
            precondition(queue != nil && queue != .semantic)
            if queue == .acoustic { acousticTurns += 1 }
        }
        precondition(acousticTurns >= 3)
        precondition(schedule.next(waveform: false, acoustic: false, semantic: false, nowMs: 1_000) == nil)
        // Verify monotonic per-queue deferrals and resets via libwavesearch.
        schedule.deferQueue(.acoustic, forSeconds: 30, nowMs: 1_000)
        precondition(schedule.deferredQueues(nowMs: 10_000) == [.acoustic])
        precondition(schedule.isDeferred(.acoustic, nowMs: 10_000))
        precondition(schedule.next(waveform: false, acoustic: true, semantic: false, nowMs: 10_000) == nil)
        precondition(schedule.next(waveform: false, acoustic: true, semantic: false, nowMs: 31_000) == .acoustic)
        schedule.deferQueue(.semantic, forSeconds: 10, nowMs: 40_000)
        schedule.resetDeferrals(.semantic)
        precondition(schedule.deferredQueues(nowMs: 41_000).isEmpty)
        let estimator = RefinementEstimator()
        estimator.record(.waveform, items: 1, seconds: 2)
        estimator.record(.waveform, items: 1, seconds: 4)
        precondition(estimator.estimates[.waveform] == nil)
        estimator.record(.waveform, items: 0, seconds: 10_000)
        estimator.record(.waveform, items: 1, seconds: .nan)
        estimator.record(.waveform, items: 1, seconds: 6)
        precondition(estimator.estimates[.waveform]?.secondsPerItem == 4)
        precondition(estimator.estimates[.acoustic] == nil)
        for _ in 0..<20 { estimator.record(.waveform, items: 1, seconds: 10) }
        precondition(estimator.estimates[.waveform]?.secondsPerItem == 10)
        var snapshot = RefinementSnapshot(mode: .balanced, activeQueue: .waveform, blocker: nil)
        snapshot.waveformPending = 120
        snapshot.estimates = estimator.estimates
        precondition(snapshot.estimate(for: .waveform)?.contains("20 min") == true)
        snapshot.waveformPending = 6
        precondition(snapshot.estimate(for: .waveform)?.contains("1 min") == true)
        snapshot.blocker = .batteryPower
        precondition(snapshot.estimate(for: .waveform) == nil)
        snapshot.blocker = nil
        snapshot.deferredQueues = [.waveform]
        precondition(snapshot.estimate(for: .waveform) == nil)
        snapshot.deferredQueues = []
        snapshot.waveformPending = 0
        precondition(snapshot.estimate(for: .waveform) == nil)
        precondition(RefinementEstimator().estimates.isEmpty, "Restart must warm up again")
        print("refinement policy, queue fairness and active processing estimates: passed")
    }
}
