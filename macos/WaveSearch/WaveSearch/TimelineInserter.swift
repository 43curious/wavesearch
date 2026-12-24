import AppKit
import Combine
import WaveSearchKit

/// An editor whose own scripting can place sounds at its playhead.
nonisolated struct TimelineEditor: Identifiable, Equatable, Sendable {
    let id: UInt32
    let name: String
    /// Resolve's script interpreter, or the REAPER application.
    let program: URL

    static let installed: [TimelineEditor] = [
        TimelineEditor(id: UInt32(WS_EDITOR_RESOLVE), name: "DaVinci Resolve", program: URL(fileURLWithPath:
            "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript")),
        TimelineEditor(id: UInt32(WS_EDITOR_REAPER), name: "REAPER", program: URL(fileURLWithPath: "/Applications/REAPER.app")),
    ].filter { FileManager.default.isExecutableFile(atPath: $0.program.path) }
}

nonisolated struct TimelineClip: Sendable {
    let url: URL
    /// Seconds, or nil for the whole file.
    var range: ClosedRange<Double>?
}

@MainActor
final class TimelineInserter: ObservableObject {
    static let shared = TimelineInserter()
    static let maximumClips = 100

    @Published private(set) var isInserting = false
    @Published private(set) var status = ""
    private var task: Task<Void, Never>?

    /// References the originals with the range as an in and out point, or
    /// inserts copies when the import preference asks for them.
    func insert(_ files: [SoundFile], range: ClosedRange<Double>?, duration: Double,
                in editor: TimelineEditor, behavior: AudioImportBehavior? = nil) {
        guard !isInserting, !files.isEmpty else { return }
        guard files.count <= Self.maximumClips else {
            status = String(localized: "Insert up to \(Self.maximumClips.formatted()) sounds at a time")
            return
        }
        let behavior = behavior ?? .current()
        let generation = BlockingWorkRegistry.hostFiles.generation
        isInserting = true
        status = String(localized: "Inserting in \(editor.name)…")
        task = Task { [weak self] in
            defer { self?.isInserting = false; self?.task = nil }
            do {
                var clips: [TimelineClip] = []
                for file in files {
                    let url = try await audioImportURL(file: file, startFraction: range?.lowerBound ?? 0, endFraction: range?.upperBound ?? 1,
                                                       behavior: behavior, expectedGeneration: generation)
                    let trims = behavior == .keepInPlace && duration > 0 // Copies are already trimmed.
                    clips.append(TimelineClip(url: url, range: trims ? range.map { $0.lowerBound * duration...$0.upperBound * duration } : nil))
                }
                let message = try await Self.run(clips, in: editor, generation: generation)
                self?.status = message
            } catch is CancellationError {
                self?.status = String(localized: "Insertion canceled")
            } catch {
                self?.status = String(localized: "Could not insert: \(error.localizedDescription)")
            }
        }
    }

    func clearStatus() { if !isInserting { status = "" } }

    private static func run(_ clips: [TimelineClip], in editor: TimelineEditor, generation: UInt64) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WaveSearch-\(UUID().uuidString)", isDirectory: true)
        let script = folder.appendingPathComponent("insert.lua")
        let isReaper = editor.id == UInt32(WS_EDITOR_REAPER)
        let result = await BlockingWorkRegistry.hostFiles.run(priority: .userInitiated, expectedGeneration: generation) {
            Result {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(Self.script(for: clips, editor: editor.id).utf8).write(to: script)
                guard !isReaper else { return "" }
                defer { try? FileManager.default.removeItem(at: folder) }
                return try Self.output(of: editor.program, script: script)
            }
        }
        guard let output = try result?.get() else { throw CancellationError() }
        if isReaper {
            // REAPER reads the script after this returns; the system empties the temporary folder.
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: editor.program, configuration: .init())
            return String(localized: "Sent to \(editor.name)")
        }
        return message(for: output, editor: editor.name)
    }

    private nonisolated static func script(for clips: [TimelineClip], editor: UInt32) throws -> String {
        let paths = clips.map { strdup($0.url.path) }
        defer { paths.forEach { free($0) } }
        let raw = zip(clips, paths).map { clip, path in
            WSTimelineClip(path: UnsafePointer(path), start_seconds: clip.range?.lowerBound ?? 0, end_seconds: clip.range?.upperBound ?? 0)
        }
        guard let text = ws_timeline_script_v1(editor, raw, UInt32(raw.count)) else {
            throw NSError(domain: "WaveSearch.Timeline", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: ws_last_error_message().map { String(cString: $0) } ?? ""])
        }
        defer { ws_selects_json_free_v1(text) }
        return String(cString: text)
    }

    private nonisolated static func output(of program: URL, script: URL) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = program
        process.arguments = ["-q", script.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning && Date() < deadline && !Task.isCancelled { usleep(20_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        try Task.checkCancellation()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private static func message(for output: String, editor: String) -> String {
        func says(_ status: String) -> Bool { output.contains("WAVESEARCH \(status)") }
        if says("ok") { return String(localized: "Inserted at the playhead in \(editor)") }
        if says("not-connected") {
            return String(localized: "Open DaVinci Resolve Studio and set External scripting to Local in Preferences > System > General")
        }
        if says("import-failed") { return String(localized: "\(editor) could not import this sound") }
        if says("track-failed") || says("insert-failed") { return String(localized: "\(editor) could not insert the sound") }
        return String(localized: "Open a timeline in \(editor) first") // Its interpreter can stop without a message.
    }
}
