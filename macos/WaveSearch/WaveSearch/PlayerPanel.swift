import SwiftUI
@preconcurrency import AVFoundation
import WaveSearchKit
import AppKit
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
}

/// One-way handoff: preparation owns the player off-main until this wrapper is
/// returned; only the main actor may then take it, once. No background references
/// survive preparation, and the non-Sendable transport never escapes otherwise.
nonisolated final class PreparedPreviewPlayer: @unchecked Sendable {
    private var player: (any PreviewPlayback)?

    init(_ player: any PreviewPlayback) {
        self.player = player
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
    let spectrogram = SpectrogramController()
    @Published private(set) var autoplayOnSelect: Bool

    private var player: (any PreviewPlayback)?
    private var timer: Timer?
    private var shuttleTimer: Timer?
    private let preparationWorker: LatestRequestWorker<URL, PreparedPreviewPlayer?>
    private var isSuspended = false
    private enum PlaybackIntent { case none, onSelection, play }
    private var playbackIntent: PlaybackIntent = .none
    private var analysisLoadTask: Task<Void, Never>?
    private let maxShuttleMultiplier: Double = 32
    private let volumeDefaultsKey = "ws_preview_volume_v1"
    private let preferences: UserDefaults
    static let autoplayKey = "ws_preview_autoplay_v1"

    init(preferences: UserDefaults = .standard, prepare: @escaping @Sendable (URL) -> PreparedPreviewPlayer? = { url in
        guard !Task.isCancelled else { return nil }
        // Preserve native multichannel/codec playback when the pitch graph
        // cannot represent this source. The interface disables pitch explicitly.
        let player: any PreviewPlayback
        if let pitched = try? PitchedPreviewPlayback(url: url) { player = pitched }
        else if let plain = try? AVAudioPlayer(contentsOf: url) {
            plain.prepareToPlay()
            player = plain
        } else { return nil }
        guard !Task.isCancelled else { return nil }
        player.enableRate = true
        player.rate = 1
        guard !Task.isCancelled else { return nil }
        return PreparedPreviewPlayer(player)
    }) {
        self.preferences = preferences
        autoplayOnSelect = preferences.bool(forKey: Self.autoplayKey)
        preparationWorker = LatestRequestWorker(operation: { url in
            let task = Task.detached(priority: .userInitiated) { () -> PreparedPreviewPlayer? in
                guard !Task.isCancelled else { return nil }
                return prepare(url)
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

    private func prepare(_ file: SoundFile, intent: PlaybackIntent) {
        spectrogram.clear()
        preparationWorker.cancel()
        analysisLoadTask?.cancel()
        player?.stop()
        player = nil
        pitchAvailable = false
        stopTimer()
        stopShuttle()

        let fileURL = file.url
        WaveformSignposts.event("FileSelected", fileID: file.id)
        currentFile = file
        waveformData = nil
        normalizationGainDB = 0
        isAnalyzingWaveform = true
        isPlaying = false
        isPreparing = true
        playbackIntent = intent
        selection = nil
        progress = 0
        duration = 0

        preparationWorker.submit(fileURL) { [weak self] prepared in
            guard let self, self.currentFile == file else { return }
            self.player = prepared?.takePlayer()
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
        prepare(file, intent: playbackIntent)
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

struct AudioFileMetadata: Sendable, Equatable {
    let bitDepth: Int?
    let bitRateKbps: Int?
    let sampleRate: Double?
    let channels: Int?

    var resolutionText: String {
        guard let sampleRate else { return "—" }
        let rate = sampleRate / 1_000
        let rateText = abs(rate.rounded() - rate) < 0.05
            ? String(Int(rate.rounded()))
            : rate.formatted(.number.precision(.fractionLength(1)))
        if let bitDepth, bitDepth > 0 { return "\(bitDepth)/\(rateText)" }
        if let bitRateKbps, bitRateKbps > 0 { return "\(bitRateKbps)k/\(rateText)" }
        return "—/\(rateText)"
    }

    var channelText: String {
        channels.map(String.init) ?? "—"
    }

    /// A catalog hit avoids opening AVAudioFile for each visible result. Source
    /// stats are captured by the worker before/after this lookup, as for fallback.
    nonisolated static func indexed(_ file: SoundFile, signature: WaveformSourceSignature) -> AudioFileMetadata? {
        var stored = WSFileMetadata()
        stored.struct_size = UInt32(MemoryLayout<WSFileMetadata>.size)
        let required = UInt32(WS_FILE_METADATA_CHANNELS | WS_FILE_METADATA_SAMPLE_RATE
            | WS_FILE_METADATA_BIT_DEPTH | WS_FILE_METADATA_ENCODING)
        guard ws_file_metadata_v1(Int32(file.id), &stored) == 1,
              stored.content_hash == file.contentHash,
              stored.file_size == signature.fileSize,
              stored.mtime_ns == signature.modificationNanoseconds,
              stored.known_fields & required == required else { return nil }
        return .init(bitDepth: Int(stored.bit_depth), bitRateKbps: nil,
                     sampleRate: Double(stored.sample_rate), channels: Int(stored.channels))
    }

    nonisolated static func inspect(path: String) -> AudioFileMetadata {
        guard let audioFile = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
            return AudioFileMetadata(bitDepth: nil, bitRateKbps: nil, sampleRate: nil, channels: nil)
        }
        let format = audioFile.fileFormat
        let stream = format.streamDescription.pointee
        let sampleRate = stream.mSampleRate > 0 ? stream.mSampleRate : nil
        let channels = stream.mChannelsPerFrame > 0 ? Int(stream.mChannelsPerFrame) : nil
        let bitDepth = stream.mBitsPerChannel > 0 ? Int(stream.mBitsPerChannel) : nil

        var bitRateKbps: Int?
        if let encodedRate = format.settings[AVEncoderBitRateKey] as? NSNumber, encodedRate.intValue > 0 {
            bitRateKbps = max(1, encodedRate.intValue / 1_000)
        } else if bitDepth == nil, audioFile.length > 0, audioFile.processingFormat.sampleRate > 0,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let byteCount = attributes[.size] as? NSNumber {
            let estimate = (byteCount.doubleValue * 8) / (Double(audioFile.length) / audioFile.processingFormat.sampleRate) / 1_000
            if estimate.isFinite { bitRateKbps = max(1, Int(min(estimate, Double(Int32.max)))) }
        }
        return AudioFileMetadata(bitDepth: bitDepth, bitRateKbps: bitRateKbps, sampleRate: sampleRate, channels: channels)
    }
}

@MainActor
final class AudioMetadataSignal: ObservableObject {}

@MainActor
final class AudioMetadataStore {
    static let shared = AudioMetadataStore()

    /// Not published: each row observes only its own path's signal, so one
    /// completion redraws one row instead of every visible row.
    private(set) var values: [String: AudioFileMetadata] = [:]
    private let signals = NSMapTable<NSString, AudioMetadataSignal>.strongToWeakObjects()
    private var pending: [String: (file: SoundFile, generation: UInt64, token: UUID)] = [:]
    private var inFlight = 0
    private var signatures: [String: WaveformSourceSignature] = [:]
    private var recent: [String] = []
    private let capacity = 256
    private let inspectSource: @Sendable (String) -> AudioFileMetadata

    init(inspect: @escaping @Sendable (String) -> AudioFileMetadata = { AudioFileMetadata.inspect(path: $0) }) {
        inspectSource = inspect
    }

    /// The change signal for `path`, shared by every view showing that path
    /// and released with the last of them.
    func signal(for path: String) -> AudioMetadataSignal {
        if let signal = signals.object(forKey: path as NSString) { return signal }
        let signal = AudioMetadataSignal()
        signals.setObject(signal, forKey: path as NSString)
        return signal
    }

    private func changed(_ path: String) {
        signals.object(forKey: path as NSString)?.objectWillChange.send()
    }

    func metadata(for file: SoundFile) -> AudioFileMetadata? {
        signatures[file.path]?.contentHash == file.contentHash ? values[file.path] : nil
    }

    /// Inspects `file` in the background, independent of any view.
    func load(_ file: SoundFile) {
        Task { await inspect(file) }
    }

    /// Inspects `file` for a visible row. Cancelling the caller, as SwiftUI
    /// does when the row disappears, skips a native inspection that has not
    /// started yet and keeps whatever was cached before.
    func loadWhileVisible(_ file: SoundFile) async {
        await inspect(file)
    }

    private func inspect(_ file: SoundFile) async {
        // ponytail: at most 32 visible-row inspections; fast-scrolled rows retry
        // on reappearance rather than building an unbounded background queue.
        let path = file.path
        let generation = BlockingWorkRegistry.hostFiles.generation
        guard pending[path]?.file != file || pending[path]?.generation != generation else { return }
        guard inFlight < 32, !Task.isCancelled else { return }
        let cached = values[path]
        let cachedSignature = signatures[path]
        let inspect = inspectSource
        let token = UUID()
        pending[path] = (file, generation, token)
        inFlight += 1
        defer { inFlight -= 1 }
        let result = await BlockingWorkRegistry.hostFiles.run(expectedGeneration: generation) {
            () -> (WaveformSourceSignature, AudioFileMetadata)? in
            guard let signature = try? WaveformSourceSignature.capture(file, analyzerVersion: 0) else { return nil }
            if cachedSignature == signature, let cached {
                return (signature, cached)
            }
            // The registry cancels this task with its caller.
            guard let inspected = AudioFileMetadata.indexed(file, signature: signature)
                ?? (Task.isCancelled ? nil : inspect(path)) else { return nil }
            guard signature == (try? WaveformSourceSignature.capture(file, analyzerVersion: 0)) else { return nil }
            return (signature, inspected)
        }
        guard pending[path]?.token == token else { return }
        pending.removeValue(forKey: path)
        if Task.isCancelled, (result ?? nil) == nil { return }
        recent.removeAll { $0 == path }
        if let entry = result ?? nil {
            // A new signature can change `metadata(for:)` for an equal value.
            if signatures[path] != entry.0 || values[path] != entry.1 {
                signatures[path] = entry.0
                values[path] = entry.1
                changed(path)
            }
            recent.append(path)
            if recent.count > capacity {
                let expired = recent.removeFirst()
                values.removeValue(forKey: expired)
                signatures.removeValue(forKey: expired)
                changed(expired)
            }
        } else if values[path] != nil || signatures[path] != nil {
            values.removeValue(forKey: path)
            signatures.removeValue(forKey: path)
            changed(path)
        }
    }
}

/// Observes the player and `SearchState` for the selected sound, not `AppStore`.
struct GlobalPlaybackBar: View {
    let store: AppStore
    @ObservedObject var search: SearchState
    @ObservedObject private var player = PlayerController.shared

    private var file: SoundFile? { player.currentFile ?? search.selectedFile }

    var body: some View {
        ZStack {
            HStack(spacing: 16) {
                HStack(spacing: 18) {
                    Button {
                        guard let file else { return }
                        NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: "")
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    .disabled(file == nil)

                    FavouriteToolbarButton(store: store, selects: store.selects, file: file)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.fill")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { player.volume },
                            set: { player.setVolume($0) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.small)
                    .frame(width: 132)
                    .accessibilityLabel("Preview volume")
                    .accessibilityValue("\(Int(player.volume * 100)) percent")
                    Image(systemName: "speaker.wave.3.fill")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }

            HStack(spacing: 12) {
                ElapsedTimeText(position: player.position, duration: player.duration)
                    .frame(width: 58, alignment: .trailing)

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 42, height: 42)
                        .foregroundStyle(.white)
                        .background(AppTheme.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(file == nil)
                .accessibilityLabel(player.isPlaying ? "Pause preview" : "Play preview")
                .help(player.isPreparing ? "Playback will start when preparation finishes" : "Play or pause preview (Space)")

                Text(timeString(player.duration))
                    .frame(width: 58, alignment: .leading)
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .frame(height: 64)
        .background(AppTheme.chrome)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct FavouriteToolbarButton: View {
    let store: AppStore
    @ObservedObject var selects: SelectsState
    let file: SoundFile?

    var body: some View {
        let favourite = file.map { store.isFavourite($0) } == true
        Button {
            guard let file else { return }
            store.toggleFavourite(file)
        } label: {
            Label("Favourite", systemImage: favourite ? "star.fill" : "star")
        }
        .disabled(file == nil)
        .accessibilityValue(favourite ? "Favourite" : "Not a favourite")
    }
}

private struct ElapsedTimeText: View {
    @ObservedObject var position: PlaybackPosition
    let duration: Double

    var body: some View { Text(timeString(position.fraction * duration)) }
}

/// The waveform fills the panel; transport, range, loudness and editor controls
/// share a narrow column on its right.
struct PlayerPanel: View {
    let file: SoundFile
    /// Not observed: the workspace is already disabled while the library is unusable.
    let store: AppStore
    @ObservedObject private var player = PlayerController.shared
    @StateObject private var clipboard = AudioImportClipboard()
    @State private var showsSpectrum = false

    private var isCurrent: Bool { player.currentFile == file }

    private var rangeDescription: String {
        guard isCurrent, let range = player.selection else { return String(localized: "Whole file") }
        return String(localized: "In \(timeString(range.lowerBound * player.duration)), out \(timeString(range.upperBound * player.duration))")
    }

    private var loudness: (lufs: String, peak: String)? {
        guard isCurrent, let loudness = player.waveformData?.loudness, loudness.analysisComplete else { return nil }
        let format: (Double?) -> String = { $0.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "—" }
        return (format(loudness.integratedLUFS), format(loudness.samplePeakDBFS))
    }

    private func refreshSpectrum() {
        if showsSpectrum, isCurrent { player.spectrogram.load(file, range: player.selection) }
        else { player.spectrogram.clear() }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text(file.displayName)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.displayName)
                if showsSpectrum { SpectrogramView(model: player.spectrogram) }
                PreviewTimeline(file: file, position: player.position, rangeDescription: rangeDescription)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            controls
                .frame(width: 214)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: showsSpectrum ? 400 : 290)
        .background(AppTheme.panelSunken)
        .onChange(of: file) { _, _ in clipboard.cancel(); refreshSpectrum() }
        .onChange(of: player.selection) { _, _ in refreshSpectrum() }
        .onChange(of: showsSpectrum) { _, _ in refreshSpectrum() }
        .onAppear { refreshSpectrum() }
        .onDisappear { clipboard.cancel(); player.spectrogram.clear() }
        .onChange(of: clipboard.status) { _, status in
            if !status.isEmpty { announceAccessibility(status) }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Toggle("Loop", isOn: Binding(get: { player.loops }, set: { player.setLoops($0) }))
                    .help("Loop the selected range, or the whole file when no range is selected")
                    .disabled(!isCurrent)
                Toggle("Spectrogram", isOn: $showsSpectrum)
            }
            .toggleStyle(.button)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Rate").foregroundStyle(.secondary)
                    Picker("Rate", selection: Binding(get: { player.previewRate }, set: { player.setPreviewRate($0) })) {
                        ForEach(PreviewRate.allCases) { rate in Text(rate.title).tag(rate) }
                    }
                    .labelsHidden()
                    .disabled(!isCurrent)
                }
                GridRow {
                    Text("Pitch").foregroundStyle(.secondary)
                    Picker("Pitch", selection: Binding(get: { player.pitchSemitones }, set: { player.setPitchSemitones($0) })) {
                        ForEach(-12...12, id: \.self) { value in
                            Text("\(value.formatted(.number.sign(strategy: .always()))) st").tag(value)
                        }
                    }
                    .labelsHidden()
                    .accessibilityValue("\(player.pitchSemitones.formatted()) semitones")
                    .disabled(!isCurrent || !player.pitchAvailable)
                    .help("Preview pitch in semitones; rate and exports stay independent. Unavailable for unsupported playback formats.")
                }
            }

            Divider()

            Group {
                if isCurrent, let range = player.selection {
                    Text("\(timeString(range.lowerBound * player.duration)) – \(timeString(range.upperBound * player.duration))")
                        .monospacedDigit()
                } else {
                    Text("Whole file")
                }
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel(rangeDescription)

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                if let loudness {
                    Text("\(loudness.lufs) LUFS")
                    Text("\(loudness.peak) dBFS sample peak")
                } else {
                    Text(player.isAnalyzingWaveform ? "Analyzing loudness" : "Loudness unknown")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Original whole-file loudness and sample peak")

            Spacer(minLength: 0)

            Button {
                clipboard.copy(file: file, range: player.selection) {
                    store.canUseLibrary && store.selectedFile == file
                }
            } label: {
                Label("Copy for Editor", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(!isCurrent || clipboard.isCopying)
            .help("Copy a file URL using your editor import preference; selected ranges are trimmed only in Copy files to Exports mode")

            if !clipboard.status.isEmpty {
                Text(clipboard.status)
                    .font(.caption)
                    .lineLimit(3)
                    .accessibilityLabel("Editor copy status")
                    .accessibilityValue(clipboard.status)
            }
        }
        .font(.system(size: 11))
        .controlSize(.small)
    }
}

/// Waveform and elapsed time. This view does not observe `PlaybackPosition`;
/// only the playhead, played mask, time label and accessibility value do.
private struct PreviewTimeline: View {
    let file: SoundFile
    let position: PlaybackPosition
    let rangeDescription: String
    @ObservedObject private var player = PlayerController.shared

    private var isCurrent: Bool { player.currentFile == file }

    /// Player state the position children need, passed as inputs so they
    /// refresh when it changes even while paused.
    private var status: TimelineStatus {
        TimelineStatus(
            ready: isCurrent && !player.isPreparing,
            duration: player.duration,
            analysis: !isCurrent || player.isAnalyzingWaveform
                ? String(localized: "Analyzing waveform") : player.waveformData == nil ? String(localized: "Waveform unavailable") : String(localized: "Waveform ready")
        )
    }

    var body: some View {
        VStack(spacing: 6) {
            WaveformView(
                data: isCurrent ? player.waveformData : nil,
                position: position,
                onSeek: { fraction in
                    player.seek(to: fraction)
                },
                dragPayloadProvider: { start, end in
                    try await dragPayloadForClip(file: file, startFraction: start, endFraction: end)
                },
                selection: Binding(get: { player.selection }, set: { player.setSelection($0) })
            )
            .id("\(file.id):\(file.contentHash):\(file.path)")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Waveform")
            .modifier(TimelineAccessibilityValue(position: position, status: status, rangeDescription: rangeDescription))
            .accessibilityHint("Adjust to seek; use the actions to set or clear the range")
            .accessibilityAdjustableAction { direction in
                guard isCurrent, player.duration > 0 else { return }
                let step = 1 / player.duration
                player.seek(to: position.fraction + (direction == .increment ? step : -step))
            }
            .accessibilityAction(named: "Set in point") { player.markIn() }
            .accessibilityAction(named: "Set out point") { player.markOut() }
            .accessibilityAction(named: "Clear Range") { player.setSelection(nil) }

            TimelinePositionText(position: position, status: status)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}

private struct TimelineStatus: Equatable {
    let ready: Bool
    let duration: Double
    let analysis: String

    func positionDescription(_ fraction: Double) -> String {
        guard ready else { return String(localized: "Preparing preview") }
        guard duration > 0 else { return String(localized: "Preview unavailable") }
        return String(localized: "\(timeString(fraction * duration)) of \(timeString(duration))")
    }
}

private struct TimelinePositionText: View {
    @ObservedObject var position: PlaybackPosition
    let status: TimelineStatus

    var body: some View { Text(status.positionDescription(position.fraction)) }
}

/// Re-evaluating a modifier on each tick leaves its content (the waveform)
/// untouched; only the accessibility value string is rebuilt.
private struct TimelineAccessibilityValue: ViewModifier {
    @ObservedObject var position: PlaybackPosition
    let status: TimelineStatus
    let rangeDescription: String

    func body(content: Content) -> some View {
        content.accessibilityValue(Text(verbatim: "\(status.analysis). \(status.positionDescription(position.fraction)). \(rangeDescription)"))
    }
}

private func timeString(_ value: Double) -> String {
    LocalizedText.position(value)
}
