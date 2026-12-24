import AppKit
import Combine

/// Keyboard/VoiceOver alternative to dragging. Uses the same import policy and
/// work admission as drags; a replaced selection cannot publish a stale URL.
@MainActor
final class AudioImportClipboard: ObservableObject {
    @Published private(set) var isCopying = false
    @Published private(set) var status = ""
    private var task: Task<Void, Never>?
    private var requestID: UUID?
    private let writeURLs: ([URL]) -> Bool

    convenience init(pasteboard: NSPasteboard = .general) {
        self.init(writeURLs: { urls in
            pasteboard.clearContents()
            return pasteboard.writeObjects(urls as [NSURL])
        })
    }

    init(writeURLs: @escaping ([URL]) -> Bool) {
        self.writeURLs = writeURLs
    }

    func copy(
        files: [SoundFile], range: ClosedRange<Double>?, behavior: AudioImportBehavior? = nil,
        canPublish: @escaping () -> Bool = { true }
    ) {
        cancel()
        let behavior = behavior ?? .current()
        let id = UUID()
        let generation = BlockingWorkRegistry.hostFiles.generation
        requestID = id
        isCopying = true
        status = String(localized: "Preparing audio for editor…")
        task = Task { [weak self] in
            defer {
                if let self, self.requestID == id {
                    self.isCopying = false
                    self.task = nil
                }
            }
            var urls: [URL] = []
            // Copies that no editor received; originals stay untouched.
            func discard() { if behavior == .copyToExports { urls.forEach { try? FileManager.default.removeItem(at: $0) } } }
            do {
                for file in files {
                    urls.append(try await audioImportURL(
                        file: file, startFraction: range?.lowerBound ?? 0,
                        endFraction: range?.upperBound ?? 1, behavior: behavior,
                        expectedGeneration: generation
                    ))
                }
                guard let self, !Task.isCancelled, self.requestID == id else { return discard() }
                guard BlockingWorkRegistry.hostFiles.generation == generation, canPublish() else {
                    discard()
                    self.status = String(localized: "Audio copy canceled")
                    return
                }
                let copied = self.writeURLs(urls)
                self.status = copied
                    ? (urls.count > 1 ? String(localized: "Copied for editor: \(urls.count.formatted()) files")
                        : behavior == .keepInPlace ? String(localized: "Original file copied for editor") : String(localized: "Exported audio copied for editor"))
                    : String(localized: "Could not copy audio for editor")
            } catch {
                discard()
                guard let self, !Task.isCancelled, self.requestID == id else { return }
                self.status = String(localized: "Could not prepare audio: \(error.localizedDescription)")
            }
        }
    }

    func cancel() {
        requestID = nil
        task?.cancel()
        task = nil
        isCopying = false
        status = ""
    }
}
