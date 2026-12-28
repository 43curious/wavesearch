@preconcurrency import AVFoundation
import WaveSearchKit

nonisolated struct RenderSettings: Equatable, Sendable {
    var rate = 1.0
    var semitones = 0
    var fadeIn = 0.0
    var fadeOut = 0.0
    /// 0 keeps the file's own sample rate.
    var sampleRate = 0.0
    var bits: UInt32 = 24
    /// Writes only this channel, as mono.
    var channel: Int?

    var changesSound: Bool { rate != 1 || semitones != 0 }
}

nonisolated enum RenderError: LocalizedError {
    case tooManyChannels
    case unavailable
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .tooManyChannels: String(localized: "Speed and pitch changes support mono and stereo sounds")
        case .unavailable: String(localized: "Pitch processing is not available on this Mac")
        case .failed(let message): message
        }
    }
}

/// Renders part of a file as it sounds in the preview, through the same pitch
/// unit, and writes it with the core. Returns how many samples clipped.
nonisolated func renderAudio(_ source: URL, range: ClosedRange<Double> = 0...1, settings: RenderSettings, to destination: URL) throws -> UInt64 {
    let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
    guard input.length > 0 else { throw CocoaError(.fileReadCorruptFile) }
    var format = input.processingFormat
    if let channel = settings.channel {
        guard (0..<Int(format.channelCount)).contains(channel),
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1) else { throw CocoaError(.featureUnsupported) }
        format = mono
    }
    let first = min(input.length - 1, max(0, AVAudioFramePosition(Double(input.length) * range.lowerBound)))
    let last = min(input.length, max(first + 1, AVAudioFramePosition(ceil(Double(input.length) * range.upperBound))))
    let sampleRate = settings.sampleRate > 0 ? settings.sampleRate : format.sampleRate

    var next = settings.changesSound
        ? try pitchedFrames(of: input, from: first, to: last, settings: settings, format: format)
        : try plainFrames(of: input, from: first, to: last)
    if !settings.changesSound, let channel = settings.channel { next = try extracted(channel, of: next, format: format) }
    if sampleRate != format.sampleRate { next = try converted(next, from: format, to: sampleRate) }

    let handle = try source.path.withCString { path in
        var options = WSExportOptions()
        options.struct_size = UInt32(MemoryLayout<WSExportOptions>.size)
        options.sample_rate = UInt32(sampleRate)
        options.channels = format.channelCount
        options.bits = settings.bits
        options.fade_in_seconds = settings.fadeIn
        options.fade_out_seconds = settings.fadeOut
        options.source_path = path
        options.source_start_seconds = Double(first) / format.sampleRate
        var handle: UnsafeMutableRawPointer?
        try check(ws_export_create_v1(destination.path, &options, &handle))
        return handle
    }
    defer { ws_export_destroy(handle) }
    let channels = Int(format.channelCount)
    var interleaved: [Float] = []
    while let buffer = try next() {
        try Task.checkCancellation()
        let frames = Int(buffer.frameLength)
        guard let planes = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        interleaved = [Float](unsafeUninitializedCapacity: frames * channels) { output, count in
            for channel in 0..<channels {
                for frame in 0..<frames { output[frame * channels + channel] = planes[channel][frame] }
            }
            count = frames * channels
        }
        try check(ws_export_write_v1(handle, interleaved, UInt64(frames)))
    }
    var clipped: UInt64 = 0
    try check(ws_export_finish_v1(handle, &clipped))
    return clipped
}

nonisolated private func check(_ result: Int32) throws {
    guard result != 0 else { return }
    let reason = ws_last_error_message().map { String(cString: $0) } ?? ""
    if reason == "PathAlreadyExists" { throw CocoaError(.fileWriteFileExists) }
    if reason == "NoSpaceLeft" { throw CocoaError(.fileWriteOutOfSpace) }
    if reason == "AccessDenied" || reason == "PermissionDenied" { throw CocoaError(.fileWriteNoPermission) }
    throw RenderError.failed(reason)
}

private typealias FrameSource = () throws -> AVAudioPCMBuffer?

nonisolated private func plainFrames(of file: AVAudioFile, from first: AVAudioFramePosition, to last: AVAudioFramePosition) throws -> FrameSource {
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768) else { throw CocoaError(.fileReadUnknown) }
    file.framePosition = first
    return {
        guard file.framePosition < last else { return nil }
        buffer.frameLength = 0
        try file.read(into: buffer, frameCount: AVAudioFrameCount(min(AVAudioFramePosition(buffer.frameCapacity), last - file.framePosition)))
        guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return buffer
    }
}

nonisolated private func extracted(_ channel: Int, of source: @escaping FrameSource, format: AVAudioFormat) throws -> FrameSource {
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else { throw CocoaError(.fileReadUnknown) }
    return {
        guard let input = try source(), let planes = input.floatChannelData else { return nil }
        buffer.frameLength = input.frameLength
        buffer.floatChannelData![0].update(from: planes[channel], count: Int(input.frameLength))
        return buffer
    }
}

nonisolated private func pitchedFrames(of file: AVAudioFile, from first: AVAudioFramePosition, to last: AVAudioFramePosition,
                                       settings: RenderSettings, format: AVAudioFormat) throws -> FrameSource {
    guard format.channelCount <= 2 else { throw RenderError.tooManyChannels }
    guard PitchedPreviewPlayback.isAvailable, last - first <= AVAudioFramePosition(UInt32.max) else { throw RenderError.unavailable }
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let pitch = AVAudioUnitTimePitch()
    engine.attach(node)
    engine.attach(pitch)
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
    let matrix = try settings.channel.map { _ in try ChannelMatrix(channels: Int(file.processingFormat.channelCount)) }
    if let matrix {
        engine.attach(matrix.unit)
        engine.connect(node, to: matrix.unit, format: file.processingFormat)
        engine.connect(matrix.unit, to: pitch, format: format)
    } else {
        engine.connect(node, to: pitch, format: format)
    }
    engine.connect(pitch, to: engine.mainMixerNode, format: format)
    try PitchedPreviewPlayback.configure(pitch, channels: format.channelCount)
    pitch.rate = Float(settings.rate)
    pitch.pitch = Float(settings.semitones * 100)
    if let channel = settings.channel {
        engine.prepare()
        try matrix?.solo(channel)
    }
    try engine.start()
    node.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(last - first), at: nil)
    node.play()
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
          let trimmed = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { throw CocoaError(.fileReadUnknown) }
    var skip = Int((pitch.auAudioUnit.latency * format.sampleRate).rounded())
    var remaining = max(1, Int((Double(last - first) / settings.rate).rounded()))
    return {
        while remaining > 0 {
            guard try engine.renderOffline(buffer.frameCapacity, to: buffer) == .success else { throw RenderError.unavailable }
            let rendered = Int(buffer.frameLength)
            let dropped = min(skip, rendered)
            skip -= dropped
            let count = min(rendered - dropped, remaining)
            guard count > 0 else { continue }
            remaining -= count
            trimmed.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(format.channelCount) {
                trimmed.floatChannelData![channel].update(from: buffer.floatChannelData![channel] + dropped, count: count)
            }
            return trimmed
        }
        node.stop()
        engine.stop()
        return nil
    }
}

/// The converter asks for input inside `convert`, on the calling thread, so this
/// state is never shared. Xcode 26's SDK marks the input block `@Sendable`.
nonisolated private final class ConverterInput: @unchecked Sendable {
    private let source: FrameSource
    private(set) var failure: Error?

    init(_ source: @escaping FrameSource) { self.source = source }

    func next() -> AVAudioPCMBuffer? {
        do { return try source() } catch {
            failure = error
            return nil
        }
    }
}

nonisolated private func converted(_ source: @escaping FrameSource, from format: AVAudioFormat, to sampleRate: Double) throws -> FrameSource {
    guard let output = format.channelLayout.map({ AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: $0) })
            ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: format.channelCount, interleaved: false),
          let converter = AVAudioConverter(from: format, to: output) else { throw CocoaError(.featureUnsupported) }
    converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
    let input = ConverterInput(source)
    var finished = false
    return {
        guard !finished, let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 32_768) else { return nil }
        var problem: NSError?
        let status = converter.convert(to: buffer, error: &problem) { _, status in
            let next = input.next()
            status.pointee = next == nil ? .endOfStream : .haveData
            return next
        }
        if let error = input.failure ?? problem { throw error }
        finished = status == .endOfStream
        return buffer.frameLength > 0 ? buffer : nil
    }
}
