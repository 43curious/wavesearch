import Foundation
@preconcurrency import AVFoundation
import Combine

/// The preview owns one transport after preparation hands it to the main actor.
/// Native output and a controlled test clock share the same playback commands.
nonisolated protocol PreviewPlayback: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    var enableRate: Bool { get set }
    var rate: Float { get set }
    var pitch: Float { get set }
    var supportsPitch: Bool { get }
    var numberOfLoops: Int { get set }
    var volume: Float { get set }
    var channelCount: Int { get }
    /// The channel playing alone. Players without a matrix ignore changes.
    var soloChannel: Int? { get set }
    func play() -> Bool
    func pause()
    func stop()
    func setVolume(_ volume: Float, fadeDuration duration: TimeInterval)
}

// Legacy transport remains available for focused fixtures; product preview uses
// AVAudioEngine so rate and pitch can be adjusted independently.
extension AVAudioPlayer: nonisolated PreviewPlayback {
    nonisolated var pitch: Float { get { 0 } set {} }
    nonisolated var supportsPitch: Bool { false }
    nonisolated var channelCount: Int { numberOfChannels }
    nonisolated var soloChannel: Int? { get { nil } set {} }
}

/// One-way handoff: preparation owns the player off-main until this wrapper is
/// returned; only the main actor may then take it, once. No background references
/// survive preparation, and the non-Sendable transport never escapes otherwise.
nonisolated final class PreparedPreviewPlayer: @unchecked Sendable {
    private var player: (any PreviewPlayback)?
    /// Empty for mono sounds.
    let channelNames: [String]

    init(_ player: any PreviewPlayback, channelNames: [String] = []) {
        self.player = player
        self.channelNames = channelNames
    }

    @MainActor
    func takePlayer() -> (any PreviewPlayback)? {
        defer { player = nil }
        return player
    }
}

/// The playhead, published apart from `PlayerController` so the transport tick
/// redraws only the views that show it, not every observer of the player.
@MainActor
final class PlaybackPosition: ObservableObject {
    @Published fileprivate(set) var fraction: Double = 0
}

@MainActor
final class PlayerController: ObservableObject {
    static let shared = PlayerController()

    @Published private(set) var isPlaying: Bool = false
    /// Observe `position` to follow the playhead; it changes on every tick.
    let position = PlaybackPosition()
    private(set) var progress: Double {
        get { position.fraction }
        set { if position.fraction != newValue { position.fraction = newValue } }
    }
    @Published private(set) var currentFile: SoundFile?
    @Published private(set) var waveformData: WaveformData?
    @Published private(set) var duration: Double = 0
    @Published private(set) var shuttleSpeed: Double = 0
    @Published private(set) var volume: Double = 0.8
    @Published private(set) var normalizationGainDB: Double = 0
    @Published private(set) var isAnalyzingWaveform: Bool = false
    @Published private(set) var isPreparing = false
    @Published private(set) var selection: ClosedRange<Double>?
    @Published private(set) var loops = false
    @Published private(set) var previewRate: PreviewRate = .normal
    @Published private(set) var pitchSemitones = 0
    @Published private(set) var pitchAvailable = false
    /// One for each channel of a sound that has several; the name can be empty.
    @Published private(set) var channelNames: [String] = []
    @Published private(set) var soloChannel: Int?
    let spectrogram = SpectrogramController()
    @Published private(set) var autoplayOnSelect: Bool

    private var player: (any PreviewPlayback)?
    private var timer: Timer?
    private var shuttleTimer: Timer?
    private let preparationWorker: LatestRequestWorker<Source, PreparedPreviewPlayer?>
    private struct Source: Sendable {
        let url: URL
        let channel: Int?
    }
    private var isSuspended = false
    private enum PlaybackIntent { case none, onSelection, play }
    private var playbackIntent: PlaybackIntent = .none
    private var analysisLoadTask: Task<Void, Never>?
    private let maxShuttleMultiplier: Double = 32
    private let volumeDefaultsKey = "ws_preview_volume_v1"
    private let preferences: UserDefaults
    static let autoplayKey = "ws_preview_autoplay_v1"

    init(preferences: UserDefaults = .standard, prepare: @escaping @Sendable (URL, Int?) -> PreparedPreviewPlayer? = { url, channel in
        guard !Task.isCancelled else { return nil }
        // Preserve native multichannel/codec playback when the pitch graph
        // cannot represent this source. The interface disables pitch explicitly.
        let player: any PreviewPlayback
        if let pitched = try? PitchedPreviewPlayback(url: url, channel: channel) { player = pitched }
        else if let plain = try? AVAudioPlayer(contentsOf: url) {
            plain.prepareToPlay()
            player = plain
        } else { return nil }
        guard !Task.isCancelled else { return nil }
        player.enableRate = true
        player.rate = 1
        guard !Task.isCancelled else { return nil }
        return PreparedPreviewPlayer(player, channelNames: readChannelNames(of: url, count: player.channelCount))
    }) {
        self.preferences = preferences
        autoplayOnSelect = preferences.bool(forKey: Self.autoplayKey)
        preparationWorker = LatestRequestWorker(operation: { source in
            let task = Task.detached(priority: .userInitiated) { () -> PreparedPreviewPlayer? in
                guard !Task.isCancelled else { return nil }
                return prepare(source.url, source.channel)
            }
            // Cancellation does not release the slot until AVFoundation returns.
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        })
        if preferences.object(forKey: volumeDefaultsKey) != nil {
            volume = min(max(preferences.double(forKey: volumeDefaultsKey), 0), 1)
        }
    }

    /// nil follows the preference; explicit true also restarts an existing source.
    func load(_ file: SoundFile, autoplay: Bool? = nil) {
        guard !isSuspended else { return }
        if currentFile == file {
            if autoplay == true { playFromSelectionStart() }
            return
        }
        let intent: PlaybackIntent
        if let autoplay {
            intent = autoplay ? .play : .none
        } else {
            intent = autoplayOnSelect ? .onSelection : .none
        }
        prepare(file, intent: intent)
    }

    private func resetTransportState() {
        spectrogram.clear()
        preparationWorker.cancel()
        analysisLoadTask?.cancel()
        analysisLoadTask = nil
        player?.stop()
        player = nil
        pitchAvailable = false
        stopTimer()
        stopShuttle()
        isPlaying = false
        isPreparing = false
        playbackIntent = .none
        selection = nil
        progress = 0
        duration = 0
        waveformData = nil
        normalizationGainDB = 0
        soloChannel = nil
        channelNames = []
    }

    private func prepare(_ file: SoundFile, intent: PlaybackIntent, channel: Int? = nil) {
        resetTransportState()
        soloChannel = channel

        let fileURL = file.url
        WaveformSignposts.event("FileSelected", fileID: file.id)
        currentFile = file
        isAnalyzingWaveform = true
        isPreparing = true
        playbackIntent = intent

        preparationWorker.submit(Source(url: fileURL, channel: channel)) { [weak self] prepared in
            guard let self, self.currentFile == file else { return }
            self.player = prepared?.takePlayer()
            self.channelNames = prepared?.channelNames ?? []
            self.soloChannel = self.player?.soloChannel
            self.pitchAvailable = self.player?.supportsPitch ?? false
            self.isPreparing = false
            self.duration = self.player?.duration ?? 0
            self.player?.currentTime = self.duration * self.progress
            self.configureTransport()
            self.applyOutputGain(fade: false)
            if self.player != nil { self.beginPlayback() }
            else { self.playbackIntent = .none }
        }

        analysisLoadTask = Task { [weak self] in
            do {
                await AudioAnalysisRepository.shared.cancelBackgroundAnalysis()
                var firstStage = true
                for try await stage in AudioAnalysisRepository.shared.analysisStages(for: file) {
                    guard let self, !Task.isCancelled, self.currentFile == file else { return }
                    self.waveformData = stage
                    if firstStage {
                        WaveformSignposts.event("FirstWaveform", fileID: file.id)
                        firstStage = false
                    }
                    if stage.fidelity == .exact, !stage.loudness.analysisComplete {
                        WaveformSignposts.event("ExactEnvelope", fileID: file.id)
                    }
                    if stage.loudness.analysisComplete {
                        self.isAnalyzingWaveform = false
                        WaveformSignposts.event("LoudnessComplete", fileID: file.id)
                        self.normalizationGainDB = stage.loudness.playbackGainDB()
                        self.applyOutputGain(fade: true)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.currentFile == file else { return }
                self.isAnalyzingWaveform = false
                if self.waveformData == nil {
                    self.normalizationGainDB = 0
                    self.applyOutputGain(fade: false)
                }
            }
        }
    }

    func togglePlayPause() {
        stopShuttle()

        if isPlaying || playbackIntent != .none {
            stopPlayback()
            return
        }

        playbackIntent = currentFile == nil ? .none : .play
        beginPlayback()
    }

    /// A stable ID at a new URL is a verified move, even when re-indexing changes
    /// hash mode. Keep the range/playhead while the native player reopens it.
    func relocate(_ file: SoundFile) {
        guard !isSuspended else { return }
        guard let currentFile, currentFile.id == file.id,
              currentFile.contentHash == file.contentHash || currentFile.path != file.path else {
            load(file)
            return
        }
        guard currentFile != file else { return }
        let range = selection
        let position = progress
        prepare(file, intent: playbackIntent, channel: soloChannel)
        setSelection(range)
        seek(to: position)
    }

    func playFromSelectionStart() {
        stopShuttle()
        progress = playbackRange.lowerBound
        player?.currentTime = duration * progress
        playbackIntent = currentFile == nil ? .none : .play
        beginPlayback()
    }

    func stopPlayback() {
        playbackIntent = .none
        player?.pause()
        stopTimer()
        stopShuttle()
        isPlaying = false
        if let player, duration > 0 {
            progress = min(max(player.currentTime / duration, playbackRange.lowerBound), playbackRange.upperBound)
        }
    }

    func stepBackward() {
        startShuttle(direction: -1)
    }

    func stepForward() {
        startShuttle(direction: 1)
    }

    func stop() {
        resetTransportState()
        isAnalyzingWaveform = false
        currentFile = nil
    }

    func stopAndDrain() async {
        isSuspended = true
        let analysisTask = analysisLoadTask
        stop()
        await preparationWorker.drain()
        await spectrogram.drain()
        await analysisTask?.value
    }

    func resume() { isSuspended = false }

    func setVolume(_ value: Double) {
        volume = min(max(value, 0), 1)
        applyOutputGain(fade: true)
        preferences.set(volume, forKey: volumeDefaultsKey)
    }

    func setAutoplayOnSelect(_ enabled: Bool) {
        autoplayOnSelect = enabled
        preferences.set(enabled, forKey: Self.autoplayKey)
        if !enabled && playbackIntent == .onSelection { playbackIntent = .none }
    }

    func setLoops(_ enabled: Bool) {
        loops = enabled
        configureTransport()
    }

    func setPreviewRate(_ rate: PreviewRate) {
        stopShuttle()
        previewRate = rate
        configureTransport()
        if isPlaying { startTimer() }
    }

    func setPitchSemitones(_ value: Int) {
        pitchSemitones = min(max(value, -12), 12)
        configureTransport()
    }

    /// Plays one channel alone, or all of them. The position, range and rate stay,
    /// and the present player keeps going until its replacement is ready.
    func setSoloChannel(_ channel: Int?) {
        guard let file = currentFile, !isPreparing, channel != soloChannel,
              channel.map(channelNames.indices.contains) ?? true else { return }
        soloChannel = channel
        if let channel, player?.soloChannel != nil {
            preparationWorker.cancel() // All channels may be on their way back.
            player?.soloChannel = channel
            return
        }
        preparationWorker.submit(Source(url: file.url, channel: channel)) { [weak self] prepared in
            guard let self, self.currentFile == file else { return }
            guard let next = prepared?.takePlayer() else { self.soloChannel = self.player?.soloChannel; return }
            self.stopShuttle()
            if self.isPlaying { self.refreshPlaybackPosition() }
            self.player?.stop()
            self.player = next
            self.pitchAvailable = next.supportsPitch
            self.soloChannel = next.soloChannel
            next.currentTime = self.duration * self.progress
            self.configureTransport()
            self.applyOutputGain(fade: false)
            self.beginPlayback()
        }
    }

    /// Fractions are shared with the waveform/export UI and reset per source.
    func setSelection(_ range: ClosedRange<Double>?) {
        if let range, range.lowerBound.isFinite, range.upperBound.isFinite {
            let lower = min(max(range.lowerBound, 0), 1)
            let upper = min(max(range.upperBound, 0), 1)
            selection = lower < upper ? lower...upper : nil
        } else {
            selection = nil
        }
        configureTransport()
        if isPlaying, !playbackRange.contains(progress) { seek(to: playbackRange.lowerBound) }
    }

    func markIn() {
        guard currentFile != nil else { return }
        let upper = selection?.upperBound ?? 1
        setSelection(progress...(progress < upper ? upper : 1))
    }

    func markOut() {
        guard currentFile != nil else { return }
        let lower = selection?.lowerBound ?? 0
        setSelection((progress > lower ? lower : 0)...progress)
    }

    private var playbackRange: ClosedRange<Double> { selection ?? 0...1 }

    private func configureTransport() {
        player?.pitch = Float(pitchSemitones * 100)
        player?.rate = shuttleSpeed == 2 ? 2 : Float(previewRate.rawValue)
        // Whole-source looping is native; selected ranges use the progress tick.
        player?.numberOfLoops = loops && selection == nil ? -1 : 0
    }

    private func beginPlayback() {
        guard playbackIntent != .none, let player, duration > 0 else { return }
        if progress < playbackRange.lowerBound || progress >= playbackRange.upperBound {
            progress = playbackRange.lowerBound
            player.currentTime = duration * progress
        }
        configureTransport()
        isPlaying = player.play()
        playbackIntent = isPlaying ? .play : .none
        if isPlaying {
            WaveformSignposts.event("PreviewStarted", fileID: currentFile?.id ?? 0)
            startTimer()
        }
    }

    private func applyOutputGain(fade: Bool) {
        guard let player else { return }
        let normalization = pow(10, normalizationGainDB / 20)
        let effective = Float(min(max(volume * normalization, 0), 8))
        if fade {
            player.setVolume(effective, fadeDuration: 0.08)
        } else {
            player.volume = effective
        }
    }

    func seek(to fraction: Double) {
        guard currentFile != nil, fraction.isFinite else { return }
        stopShuttle()
        let clamped = min(max(fraction, 0), 1)
        player?.currentTime = duration * clamped
        progress = clamped
        if isPlaying { startTimer() }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshPlaybackPosition()
            }
        }
    }

    /// Update the playhead and enforce range bounds after a transport clock tick.
    func refreshPlaybackPosition() {
        guard let player, duration > 0 else { return }
        updatePlayback(player)
    }

    private func updatePlayback(_ player: any PreviewPlayback) {
        let range = playbackRange
        let position = player.currentTime / duration
        // Native time can briefly precede a requested seek. Keep the visible
        // playhead within the audition range while testing the raw end position.
        progress = min(max(position, range.lowerBound), range.upperBound)
        if position >= range.upperBound || !player.isPlaying {
            if loops && playbackIntent != .none {
                player.currentTime = duration * range.lowerBound
                progress = range.lowerBound
                isPlaying = player.play()
                playbackIntent = isPlaying ? .play : .none
                if !isPlaying { stopTimer(); stopShuttle() }
            } else {
                player.pause()
                player.currentTime = duration * range.upperBound
                progress = range.upperBound
                playbackIntent = .none
                isPlaying = false
                stopTimer()
                stopShuttle()
            }
        }
    }

    private func startShuttle(direction: Double) {
        guard let player, duration > 0 else { return }

        playbackIntent = .none
        stopTimer()

        let sameDirection = shuttleSpeed.sign == direction.sign && shuttleSpeed != 0
        let nextMultiplier = sameDirection
            ? min(abs(shuttleSpeed) * 2, maxShuttleMultiplier)
            : 2
        shuttleSpeed = direction * nextMultiplier

        shuttleTimer?.invalidate()

        if shuttleSpeed == 2 {
            player.enableRate = true
            player.rate = 2
            let position = player.currentTime / duration
            if position < playbackRange.lowerBound || position >= playbackRange.upperBound {
                player.currentTime = duration * playbackRange.lowerBound
            }
            isPlaying = player.isPlaying || player.play()
            playbackIntent = isPlaying ? .play : .none
            guard isPlaying else { stopShuttle(); return }

            shuttleTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let player = self.player, self.duration > 0 else { return }
                    self.updatePlayback(player)
                }
            }
            return
        }

        player.pause()
        player.rate = Float(previewRate.rawValue)
        isPlaying = false

        shuttleTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let player = self.player, self.duration > 0 else { return }

                let lower = self.duration * self.playbackRange.lowerBound
                let upper = self.duration * self.playbackRange.upperBound
                let newTime = min(max(player.currentTime + self.shuttleSpeed * 0.04, lower), upper)
                player.currentTime = newTime
                self.progress = newTime / self.duration

                if newTime <= lower || newTime >= upper {
                    self.stopShuttle()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func stopShuttle() {
        shuttleTimer?.invalidate()
        shuttleTimer = nil
        player?.rate = Float(previewRate.rawValue)
        shuttleSpeed = 0
    }
}

enum PreviewRate: Double, CaseIterable, Identifiable {
    case half = 0.5, slow = 0.75, normal = 1, fast = 1.5, double = 2
    var id: Double { rawValue }
    var title: String { "\(rawValue.formatted())×" }
}
