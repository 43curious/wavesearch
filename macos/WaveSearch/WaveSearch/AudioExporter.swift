import AppKit
import Combine
import SwiftUI

/// The export choices, kept between sessions.
struct ExportPreferences {
    static let folderKey = "ws_export_folder_v1"
    var preferences: UserDefaults = .standard

    var folder: URL {
        guard let bookmark = preferences.data(forKey: Self.folderKey) else { return AudioClipStorage.directory }
        var stale = false
        return (try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? AudioClipStorage.directory
    }

    func setFolder(_ url: URL) {
        preferences.set(try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
                        forKey: Self.folderKey)
    }
}

/// Renders sounds to new WAV files, one after another.
@MainActor
final class AudioExporter: ObservableObject {
    static let shared = AudioExporter()

    /// The sounds the export sheet is open for.
    @Published var choosing: [SoundFile] = []
    @Published private(set) var isExporting = false
    @Published private(set) var status = ""
    private(set) var exported: [URL] = []
    private var task: Task<Void, Never>?

    func export(_ files: [SoundFile], range: ClosedRange<Double>?, settings: RenderSettings, to folder: URL) {
        guard !isExporting, !files.isEmpty else { return }
        isExporting = true
        exported = []
        let generation = BlockingWorkRegistry.hostFiles.generation
        task = Task { [weak self] in
            var clipped: UInt64 = 0
            var problem: String?
            for (index, file) in files.enumerated() where !Task.isCancelled {
                self?.status = String(localized: "Exporting \((index + 1).formatted()) of \(files.count.formatted())…")
                let result = await BlockingWorkRegistry.hostFiles.run(priority: .userInitiated, expectedGeneration: generation) {
                    Result { try Self.render(file, range: range ?? 0...1, settings: settings, folder: folder) }
                }
                switch result {
                case .success(let output)?:
                    self?.exported.append(output.url)
                    clipped += output.clipped
                case .failure(let error)? where !(error is CancellationError):
                    problem = problem ?? error.localizedDescription
                default: break
                }
            }
            guard let self else { return }
            isExporting = false
            task = nil
            let summary = String(localized: "Exported \(exported.count.formatted()) of \(files.count.formatted())")
            if let problem { status = "\(summary). \(problem)" }
            else if clipped > 0 { status = String(localized: "\(summary). Some peaks were too loud and clipped; 32-bit float keeps them.") }
            else { status = summary }
        }
    }

    func cancel() { task?.cancel() }
    func clearStatus() { if !isExporting { status = "" } }

    private nonisolated static func render(_ file: SoundFile, range: ClosedRange<Double>, settings: RenderSettings,
                                           folder: URL) throws -> (url: URL, clipped: UInt64) {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = file.url.deletingPathExtension().lastPathComponent
        for attempt in 1..<10_000 {
            let url = folder.appendingPathComponent(attempt == 1 ? "\(name).wav" : "\(name) \(attempt).wav")
            if FileManager.default.fileExists(atPath: url.path) { continue }
            do {
                return (url, try renderAudio(file.url, range: range, settings: settings, to: url))
            } catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

struct ExportView: View {
    let files: [SoundFile]
    @ObservedObject private var player = PlayerController.shared
    @ObservedObject private var exporter = AudioExporter.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ws_export_fade_in_v1") private var fadeIn = 0.0
    @AppStorage("ws_export_fade_out_v1") private var fadeOut = 0.0
    @AppStorage("ws_export_bits_v1") private var bits = 24
    @AppStorage("ws_export_sample_rate_v1") private var sampleRate = 0.0
    @State private var appliesPreview = true
    @State private var exportsSolo = true
    @State private var folder = ExportPreferences().folder

    private var range: ClosedRange<Double>? {
        files.count == 1 && player.currentFile == files.first ? player.selection : nil
    }
    private var solo: Int? { files.count == 1 && player.currentFile == files.first ? player.soloChannel : nil }
    private var isChanged: Bool { player.previewRate != .normal || player.pitchSemitones != 0 }
    private var summary: String {
        guard files.count == 1, let file = files.first else { return LocalizedText.count(files.count, .sounds) }
        guard let range else { return file.name }
        return String(localized: "\(file.name), \(timeString(range.lowerBound * player.duration)) to \(timeString(range.upperBound * player.duration))")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export").font(.title2.bold())
            Text(summary).foregroundStyle(.secondary).lineLimit(2)
            Form {
                Toggle(isOn: Binding(get: { appliesPreview && isChanged }, set: { appliesPreview = $0 })) {
                    isChanged
                        ? Text("Apply the preview's rate (\(player.previewRate.title)) and pitch (\(player.pitchSemitones.formatted()) st)")
                        : Text("The preview plays at its original rate and pitch")
                }
                .disabled(!isChanged)
                if let solo {
                    Toggle("Only the channel playing (\(channelTitle(solo, in: player.channelNames)))", isOn: $exportsSolo)
                }
                fade("Fade in", $fadeIn)
                fade("Fade out", $fadeOut)
                Picker("Format", selection: $bits) {
                    Text("WAV, 16-bit").tag(16)
                    Text("WAV, 24-bit").tag(24)
                    Text("WAV, 32-bit float").tag(32)
                }
                Picker("Sample rate", selection: $sampleRate) {
                    Text("Same as the file").tag(0.0)
                    ForEach([44_100.0, 48_000, 88_200, 96_000, 192_000], id: \.self) { rate in
                        Text(verbatim: "\((rate / 1000).formatted()) kHz").tag(rate)
                    }
                }
                LabeledContent("Folder") {
                    HStack {
                        Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle).help(folder.path)
                        Button("Choose…", action: chooseFolder)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export") {
                    let processed = appliesPreview && isChanged
                    exporter.export(files, range: range, settings: RenderSettings(
                        rate: processed ? player.previewRate.rawValue : 1, semitones: processed ? player.pitchSemitones : 0,
                        fadeIn: fadeIn, fadeOut: fadeOut, sampleRate: sampleRate, bits: UInt32(bits),
                        channel: exportsSolo ? solo : nil), to: folder)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(exporter.isExporting)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func fade(_ title: LocalizedStringKey, _ value: Binding<Double>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = min(max($0, 0), 30) }),
                          format: .number.precision(.fractionLength(0...2)))
                    .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                Text("seconds").foregroundStyle(.secondary)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ExportPreferences().setFolder(url)
        folder = url
    }
}
