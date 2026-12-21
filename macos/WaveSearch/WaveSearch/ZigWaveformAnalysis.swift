import Foundation
@preconcurrency import AVFoundation
import WaveSearchKit

nonisolated struct WaveformCoreError: Error, CustomStringConvertible, Sendable {
    let status: Int32
    let message: String

    init(status: Int32) {
        self.status = status
        self.message = ws_last_error_message().map { String(cString: $0) } ?? String(localized: "Waveform core error \(status)")
    }

    var description: String { message }
}

nonisolated enum PersistentWaveformTier: UInt32, Sendable {
    case universal = 1
    case detailed = 2
}

nonisolated enum ExactAnalysisPurpose: Sendable, Hashable {
    case selectedEnvelopeOnly
    case selectedLoudnessComplete
    case backgroundUniversal
}

/// WVT3 blobs serialized from the analyzer's own result handle.
nonisolated struct EncodedWaveformTiers: Sendable {
    let universal: Data
    let detailed: Data?
}

nonisolated struct ExactWaveformAnalysis: Sendable {
    let waveform: WaveformData
    /// Present for loudness-complete purposes; `detailed` only for selected work.
    let tiers: EncodedWaveformTiers?
}

nonisolated extension AudioAnalyzer {
    static let codecVersion: UInt32 = 3
    private static let chunkFrames: AVAudioFrameCount = 32_768

    /// Streams host-decoded PCM through libwavesearch's analyzer for exact
    /// extrema and, for loudness purposes, BS.1770 integrated loudness, sample
    /// peak and the WVT3 tiers to persist.
    static func exact(
        file: SoundFile,
        signature: WaveformSourceSignature,
        purpose: ExactAnalysisPurpose,
        readerPreference: PCMReaderPreference = .automatic
    ) throws -> ExactWaveformAnalysis {
        let reader = try SequentialPCMReaderFactory.open(
            url: URL(fileURLWithPath: file.path),
            signature: signature,
            preference: readerPreference
        )
        let sourceChannels = reader.channelCount
        let format = reader.processingFormat
        guard sourceChannels > 0, sourceChannels <= 256,
              reader.frameCount > 0,
              format.sampleRate == reader.sampleRate,
              Int(format.channelCount) == sourceChannels,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var config = WSWaveformAnalyzerConfig()
        config.struct_size = UInt32(MemoryLayout<WSWaveformAnalyzerConfig>.size)
        config.version = 1
        config.purpose = purpose == .backgroundUniversal ? 2 : 1
        config.flags = purpose == .selectedEnvelopeOnly ? 0 : 1
        config.backend = 1
        config.sample_rate = reader.sampleRate
        config.total_frames = UInt64(reader.frameCount)
        config.channel_count = UInt32(sourceChannels)
        config.source_file_size = signature.fileSize
        config.source_mtime_ns = signature.modificationNanoseconds
        config.source_content_hash = signature.contentHash

        var analyzer: OpaquePointer?
        var status = ws_waveform_analyzer_create_v1(&config, &analyzer)
        guard status == 0, let analyzer else { throw WaveformCoreError(status: status) }
        defer { ws_waveform_analyzer_destroy(analyzer) }
        func checkCancellation() throws {
            guard Task.isCancelled else { return }
            _ = ws_waveform_analyzer_cancel(analyzer)
            throw CancellationError()
        }

        var planes = [UnsafePointer<Float>?](repeating: nil, count: sourceChannels)
        var consumed: Int64 = 0
        while consumed < reader.frameCount {
            try checkCancellation()
            buffer.frameLength = 0
            let requested = AVAudioFrameCount(min(Int64(chunkFrames), reader.frameCount - consumed))
            try reader.read(into: buffer, frameCount: requested)
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0, let sourcePlanes = buffer.floatChannelData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for ch in 0..<sourceChannels { planes[ch] = UnsafePointer<Float>(sourcePlanes[ch]) }
            var pcm = WSWaveformPCMBuffer()
            pcm.struct_size = UInt32(MemoryLayout<WSWaveformPCMBuffer>.size)
            pcm.version = 1
            pcm.layout = 1
            pcm.channel_count = UInt32(sourceChannels)
            pcm.frame_count = UInt64(frameCount)
            status = planes.withUnsafeBufferPointer { planeBuffer in
                pcm.planes = planeBuffer.baseAddress
                return ws_waveform_analyzer_push_v1(analyzer, &pcm)
            }
            guard status == 0 else { throw WaveformCoreError(status: status) }
            consumed += Int64(frameCount)
        }
        guard consumed == reader.frameCount else { throw CocoaError(.fileReadCorruptFile) }
        try checkCancellation()

        var result: OpaquePointer?
        status = ws_waveform_analyzer_finish_v1(analyzer, &result)
        guard status == 0, let result else { throw WaveformCoreError(status: status) }
        defer { ws_waveform_result_destroy(result) }

        let after = try WaveformSourceSignature.capture(file, analyzerVersion: version)
        guard after == signature else { throw CocoaError(.fileReadUnknown) }
        let tiers: EncodedWaveformTiers? = purpose == .selectedEnvelopeOnly ? nil : .init(
            universal: try serialize(result, tier: .universal),
            detailed: purpose == .selectedLoudnessComplete ? try serialize(result, tier: .detailed) : nil
        )
        return .init(waveform: try waveformData(from: result, standardizedPath: signature.standardizedPath).data, tiers: tiers)
    }

    static func decodeTier(_ blob: Data, standardizedPath: String) throws -> (PersistentWaveformTier, WaveformData) {
        var result: OpaquePointer?
        let status = blob.withUnsafeBytes { raw in
            ws_waveform_result_deserialize_wvt3_v1(
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                UInt64(raw.count),
                &result
            )
        }
        guard status == 0, let result else { throw WaveformCoreError(status: status) }
        defer { ws_waveform_result_destroy(result) }
        let (purpose, data) = try waveformData(from: result, standardizedPath: standardizedPath)
        switch purpose {
        case 1: return (.detailed, data)
        case 2: return (.universal, data)
        default: throw CocoaError(.fileReadCorruptFile)
        }
    }

    private static func serialize(_ result: OpaquePointer, tier: PersistentWaveformTier) throws -> Data {
        var required: UInt64 = 0
        var status = ws_waveform_result_serialize_wvt3_v1(result, tier.rawValue, nil, 0, &required)
        guard status == 0, required > 0, required <= 4 * 1024 * 1024 else {
            throw WaveformCoreError(status: status)
        }
        var output = Data(count: Int(required))
        status = output.withUnsafeMutableBytes { raw in
            ws_waveform_result_serialize_wvt3_v1(
                result,
                tier.rawValue,
                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                UInt64(raw.count),
                &required
            )
        }
        guard status == 0 else { throw WaveformCoreError(status: status) }
        return output
    }

    private static func waveformData(
        from result: OpaquePointer,
        standardizedPath: String
    ) throws -> (purpose: UInt32, data: WaveformData) {
        var info = WSWaveformResultInfo()
        info.struct_size = UInt32(MemoryLayout<WSWaveformResultInfo>.size)
        info.version = 1
        var status = ws_waveform_result_info_v1(result, &info)
        let renderedChannels = Int(info.rendered_channel_count)
        guard status == 0, info.level_count > 0, info.level_count <= 4, renderedChannels > 0 else {
            throw WaveformCoreError(status: status)
        }
        let bucketCounts = withUnsafeBytes(of: info.level_bucket_counts) {
            Array($0.bindMemory(to: UInt32.self).prefix(Int(info.level_count))).map(Int.init)
        }
        guard let largest = bucketCounts.max(), bucketCounts.allSatisfy({ $0 > 0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // One channel-major scratch buffer serves every level.
        let peaks = UnsafeMutableBufferPointer<WSWaveformPeak>.allocate(capacity: largest * renderedChannels)
        defer { peaks.deallocate() }
        var levels: [WaveformLevel] = []
        levels.reserveCapacity(bucketCounts.count)
        for (index, bucketCount) in bucketCounts.enumerated() {
            var required = UInt64(bucketCount * renderedChannels)
            status = ws_waveform_result_copy_level_v1(result, UInt32(index), peaks.baseAddress, required, &required)
            guard status == 0, required == UInt64(bucketCount * renderedChannels) else {
                throw WaveformCoreError(status: status)
            }
            let channels = (0..<renderedChannels).map { channel in
                [WaveformPeak](unsafeUninitializedCapacity: bucketCount) { output, initialized in
                    for bucket in 0..<bucketCount {
                        let peak = peaks[channel * bucketCount + bucket]
                        output[bucket] = .init(minimum: peak.minimum, maximum: peak.maximum)
                    }
                    initialized = bucketCount
                }
            }
            levels.append(.init(bucketCount: bucketCount, channels: channels))
        }
        let lufsValid = (info.flags & 2) != 0
        let peakValid = (info.flags & 4) != 0
        return (info.purpose, WaveformData(
            signature: .init(
                standardizedPath: standardizedPath,
                fileSize: info.source_file_size,
                modificationNanoseconds: info.source_mtime_ns,
                contentHash: info.source_content_hash,
                analyzerVersion: info.analyzer_version
            ),
            sampleRate: info.sample_rate,
            frameCount: Int64(info.frame_count),
            sourceChannelCount: Int(info.source_channel_count),
            levels: levels,
            fidelity: .exact,
            loudness: .init(
                integratedLUFS: lufsValid && info.integrated_lufs.isFinite ? info.integrated_lufs : nil,
                samplePeakDBFS: peakValid && info.sample_peak_dbfs.isFinite ? info.sample_peak_dbfs : nil,
                analysisComplete: (info.flags & 1) != 0
            )
        ))
    }
}
