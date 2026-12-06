import AVFoundation
import Foundation
import WaveSearchKit

/// Decodes compressed library files (MP3, AAC, FLAC, Ogg, ...) once with
/// AVFoundation and streams their PCM to the core, which derives the
/// fingerprint and CLAP windows as for WAV/AIFF and publishes both.
/// Blocking: call off the main actor. Refinement-generation changes cancel.
nonisolated enum HostAudioRefinement {
    enum Outcome: Equatable {
        /// No compressed file in the folder awaits analysis.
        case idle
        /// The listed file was published, recorded as undecodable, or changed.
        case resolved
        /// Listed files were missing or could not be read right now.
        case deferred
        case cancelled
        case failed(String)
    }

    private static let chunkFrames: AVAudioFrameCount = 32_768
    /// Missing files skipped per step before deferring, e.g. on an offline volume.
    private static let maxSkippedItems = 8

    static func enable() -> Bool {
        ws_host_audio_set_enabled(1) == 0
    }

    static func step(folderID: Int32, expectedGeneration: UInt64) -> Outcome {
        var after: Int32 = 0
        for _ in 0..<maxSkippedItems {
            guard ws_refinement_generation() == expectedGeneration else { return .cancelled }
            var item = WSHostAudioItem()
            item.struct_size = UInt32(MemoryLayout<WSHostAudioItem>.size)
            switch ws_host_audio_next(folderID, after, &item) {
            case 0: return after == 0 ? .idle : .deferred
            case 1: break
            default: return .failed(lastError() ?? "HostAudioListFailed")
            }
            after = item.file_id
            let path = withUnsafeBytes(of: item.path) {
                String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            // A missing file may be on an offline volume: leave it pending.
            guard FileManager.default.fileExists(atPath: path) else { continue }
            return process(item, url: URL(fileURLWithPath: path), expectedGeneration: expectedGeneration)
        }
        return .deferred
    }

    private enum DecodeResult {
        case finished(Int32)
        case lengthMismatch(counted: Int64)
        case cancelled
        case coreError(String)
    }

    private static func process(_ item: WSHostAudioItem, url: URL, expectedGeneration: UInt64) -> Outcome {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        } catch {
            return recordFailure(item, detail: "Unreadable: \(error.localizedDescription)")
        }
        let format = file.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate >= 1, format.sampleRate <= 384_000,
              format.sampleRate.rounded() == format.sampleRate,
              format.channelCount > 0, file.length > 0 else {
            return recordFailure(item, detail: "UnsupportedAudioFormat")
        }
        // Compressed lengths can be estimates. The core rejects a mismatch, so
        // retry once with the frame count the first decode produced.
        var declared = file.length
        for attempt in 0..<2 {
            switch decode(file, item: item, frames: declared, format: format, expectedGeneration: expectedGeneration) {
            case .finished(let published):
                return published >= 0 ? .resolved : .failed(lastError() ?? "HostAudioPublishFailed")
            case .lengthMismatch(let counted) where attempt == 0 && counted > 0:
                declared = counted
            case .lengthMismatch:
                return recordFailure(item, detail: "InconsistentLength")
            case .cancelled:
                return .cancelled
            case .coreError(let name):
                // Properties of the decoded audio itself: retrying cannot help.
                if ["NonFiniteSample", "InvalidPcmContract"].contains(name) { return recordFailure(item, detail: name) }
                return .failed(name)
            }
        }
        return recordFailure(item, detail: "InconsistentLength")
    }

    private static func decode(
        _ file: AVAudioFile,
        item: WSHostAudioItem,
        frames: Int64,
        format: AVAudioFormat,
        expectedGeneration: UInt64
    ) -> DecodeResult {
        guard let session = ws_host_audio_begin(
            item.file_id, item.content_hash, item.needs, frames,
            format.channelCount, UInt32(format.sampleRate)
        ) else { return .coreError(lastError() ?? "HostAudioBeginFailed") }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            ws_host_audio_cancel(session)
            return .coreError("HostAudioBufferFailed")
        }
        file.framePosition = 0
        var decoded: Int64 = 0
        var overflow = false
        while true {
            guard ws_refinement_generation() == expectedGeneration else {
                ws_host_audio_cancel(session)
                return .cancelled
            }
            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                // Decoding stopped early; any frames past it are unknown.
                break
            }
            let count = Int64(buffer.frameLength)
            if count == 0 { break }
            decoded += count
            if overflow { continue }
            guard let samples = buffer.floatChannelData?[0] else {
                ws_host_audio_cancel(session)
                return .coreError("HostAudioBufferFailed")
            }
            switch ws_host_audio_push(session, samples, count) {
            case 0: break
            case -2: overflow = true // keep counting for the retry
            default:
                let name = lastError() ?? "HostAudioPushFailed"
                ws_host_audio_cancel(session)
                return .coreError(name)
            }
        }
        if overflow || decoded != frames {
            ws_host_audio_cancel(session)
            return .lengthMismatch(counted: decoded)
        }
        let published = ws_host_audio_finish(session, expectedGeneration)
        if published == -2 { return .lengthMismatch(counted: decoded) }
        if published < 0, lastError() == "Cancelled" { return .cancelled }
        return .finished(published)
    }

    private static func recordFailure(_ item: WSHostAudioItem, detail: String) -> Outcome {
        ws_host_audio_fail(item.file_id, item.content_hash, item.needs, detail) == 0
            ? .resolved
            : .failed(lastError() ?? "HostAudioFailFailed")
    }

    private static func lastError() -> String? { ifBackendError() }
}
