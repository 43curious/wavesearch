import SwiftUI
import AppKit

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
    var selectionCount = 1
    @ObservedObject private var player = PlayerController.shared
    @StateObject private var clipboard = AudioImportClipboard()
    @ObservedObject private var inserter = TimelineInserter.shared
    @ObservedObject private var exporter = AudioExporter.shared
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
        .onChange(of: file) { _, _ in clipboard.cancel(); inserter.clearStatus(); exporter.clearStatus(); refreshSpectrum() }
        .onChange(of: player.selection) { _, _ in refreshSpectrum() }
        .onChange(of: showsSpectrum) { _, _ in refreshSpectrum() }
        .onAppear { refreshSpectrum() }
        .onDisappear { clipboard.cancel(); player.spectrogram.clear() }
        .onChange(of: clipboard.status) { _, status in
            if !status.isEmpty { announceAccessibility(status) }
        }
        .onChange(of: inserter.status) { _, status in
            if !status.isEmpty { announceAccessibility(status) }
        }
    }

    private func clearStatus() {
        clipboard.cancel()
        inserter.clearStatus()
        exporter.clearStatus()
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
                if isCurrent, player.channelNames.count > 1 {
                    GridRow {
                        Text("Channel").foregroundStyle(.secondary)
                        Picker("Channel", selection: Binding(get: { player.soloChannel }, set: { player.setSoloChannel($0) })) {
                            Text("All").tag(Int?.none)
                            Divider()
                            ForEach(player.channelNames.indices, id: \.self) { channel in
                                Text(verbatim: channelTitle(channel, in: player.channelNames)).tag(Int?.some(channel))
                            }
                        }
                        .labelsHidden()
                        .help("Listen to one channel alone, such as a single microphone")
                    }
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

            HStack(spacing: 6) {
                Button {
                    clearStatus()
                    clipboard.copy(files: store.search.targets(of: file), range: selectionCount > 1 ? nil : player.selection) {
                        store.canUseLibrary && store.selectedFile == file
                    }
                } label: {
                    Text(selectionCount > 1 ? "Copy \(selectionCount.formatted()) for Editor" : "Copy for Editor").frame(maxWidth: .infinity)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!isCurrent || clipboard.isCopying)
                .help("Copy a file URL using your editor import preference; selected ranges are trimmed only in Copy files to Exports mode")
                Button("Export…") {
                    clearStatus()
                    exporter.choosing = store.search.targets(of: file)
                }
                .disabled(exporter.isExporting)
                .help("Write what you hear to a new WAV")
            }

            ForEach(TimelineEditor.installed) { editor in
                Button {
                    clearStatus()
                    inserter.insert(store.search.targets(of: file), range: selectionCount > 1 ? nil : player.selection,
                                    duration: player.duration, in: editor)
                } label: {
                    Label("Insert in \(editor.name)", systemImage: "timeline.selection").frame(maxWidth: .infinity)
                }
                .keyboardShortcut(editor == TimelineEditor.installed.first ? KeyboardShortcut("t", modifiers: [.command, .shift]) : nil)
                .disabled(!isCurrent || inserter.isInserting)
                .help("Insert the selection at the playhead of \(editor.name)")
            }

            if !exporter.status.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(exporter.status).font(.caption).lineLimit(3)
                    if exporter.isExporting {
                        Button("Cancel") { exporter.cancel() }
                    } else if !exporter.exported.isEmpty {
                        Button("Show") { NSWorkspace.shared.activateFileViewerSelecting(exporter.exported) }
                            .help("Show the exported files in Finder")
                    }
                }
            }
            if !clipboard.status.isEmpty {
                Text(clipboard.status)
                    .font(.caption)
                    .lineLimit(3)
                    .accessibilityLabel("Editor copy status")
                    .accessibilityValue(clipboard.status)
            }
            if !inserter.status.isEmpty {
                Text(inserter.status)
                    .font(.caption)
                    .lineLimit(3)
                    .accessibilityLabel("Timeline insertion status")
                    .accessibilityValue(inserter.status)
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
                isAnalyzing: !isCurrent || player.isAnalyzingWaveform,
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

func timeString(_ value: Double) -> String {
    LocalizedText.position(value)
}
