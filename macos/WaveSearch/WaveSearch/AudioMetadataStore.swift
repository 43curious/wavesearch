import Foundation
@preconcurrency import AVFoundation
import Combine
import WaveSearchKit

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

    func modified(_ file: SoundFile) -> Date? {
        guard let signature = signatures[file.path], signature.contentHash == file.contentHash else { return nil }
        return Date(timeIntervalSince1970: Double(signature.modificationNanoseconds) / 1_000_000_000)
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
