import Foundation
@preconcurrency import AVFoundation
import AudioToolbox

nonisolated final class InspectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var names: [Int] = []
    var calls: [Int] { lock.lock(); defer { lock.unlock() }; return names }
    func record(_ id: Int) {
        lock.lock(); names.append(id); lock.unlock()
        if id == 1 { release.wait() }
    }
    func unblock() { release.signal() }
}

struct PreviewInspectionCheck {
    @MainActor
    static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wavesearch-inspection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("antiphase café 東京.wav")
        try await Task.detached {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000)!
            buffer.frameLength = 96000
            for frame in 0..<96000 {
                let hz = frame < 48000 ? 750.0 : 3000.0
                let sample = Float(0.25 * sin(Double(frame) * 2 * .pi * hz / 48000))
                buffer.floatChannelData![0][frame] = sample
                buffer.floatChannelData![1][frame] = -sample
            }
            let output = try AVAudioFile(forWriting: url, settings: format.settings)
            try output.write(from: buffer)
        }.value
        let file = SoundFile(id: 10, folderId: 1, path: url.path, name: url.lastPathComponent, durationMs: 2000, contentHash: 10)
        let original = try Data(contentsOf: url)
        let started = ContinuousClock.now
        let data = try await Task.detached {
            try SpectrogramAnalyzer.analyze(.init(file: file, range: 0...0.5, generation: 0))
        }.value
        let elapsed = started.duration(to: .now).components
        print("spectrum generated_stereo_wav first_request_ms=\(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15) columns=\(data.columns)")
        precondition(data.columns <= 256 && data.image.width == data.columns && data.image.height == 513)
        precondition(data.startSeconds == 0 && data.endSeconds == 1 && data.sampleRate == 48000)
        let pixels = data.image.dataProvider!.data! as Data
        precondition(pixels.count <= 256 * 513)
        precondition(pixels[(512 - 16) * data.columns] > 215, "Antiphase stereo lost its 750 Hz tone")
        precondition(pixels[(512 - 64) * data.columns] < 5, "Spectrum read the 3000 Hz audio outside the selected range")
        do {
            _ = try SpectrogramAnalyzer.analyze(.init(file: file, range: 1...1, generation: 0))
            preconditionFailure("An empty spectrum range was accepted")
        } catch {}

        let gate = InspectionGate()
        let controller = SpectrogramController { request in
            gate.record(request.file.id) // Deliberately ignore cancellation until native work returns.
            return SpectrogramData(image: data.image, sampleRate: Double(request.file.id), startSeconds: 0, endSeconds: 1, columns: data.columns)
        }
        func marker(_ id: Int) -> SoundFile {
            SoundFile(id: id, folderId: 1, path: url.path, name: "\(id)", durationMs: 2000, contentHash: Int64(id))
        }
        controller.load(marker(1), range: nil)
        await wait { gate.calls == [1] }
        controller.load(marker(2), range: nil)
        controller.load(marker(3), range: nil)
        gate.unblock()
        await controller.drain()
        precondition(gate.calls == [1, 3] && controller.data?.sampleRate == 3 && !controller.isLoading)
        controller.clear()
        precondition(controller.data == nil && !controller.isLoading)

        let shutdownGate = InspectionGate()
        let pending = SpectrogramController { request in
            shutdownGate.record(request.file.id)
            return data
        }
        pending.load(marker(1), range: nil)
        await wait { shutdownGate.calls == [1] }
        pending.clear()
        var drained = false
        let drain = Task { await pending.drain(); drained = true }
        await Task.yield()
        precondition(!drained, "Canceled spectrum work bypassed the actual-work drain")
        shutdownGate.unblock()
        await drain.value
        precondition(drained && pending.data == nil)
        let after = try Data(contentsOf: url)
        precondition(after == original, "Preview inspection changed source audio")
        print("PASS: spectrum range isolation, antiphase stereo, raster bounds, newest-request replacement and shutdown drain")

        // Exports trim, convert and keep every sample when nothing changes the sound.
        let exported = root.appendingPathComponent("Exportación.wav")
        try await Task.detached {
            var settings = RenderSettings()
            settings.sampleRate = 96_000
            _ = try renderAudio(url, range: 0.25...0.75, settings: settings, to: exported)
            let source = try AVAudioFile(forReading: url), output = try AVAudioFile(forReading: exported)
            let expected = Double(source.length) / 2 * 96_000 / source.processingFormat.sampleRate
            precondition(output.fileFormat.sampleRate == 96_000 && abs(Double(output.length) - expected) <= 64, "\(output.length) of \(expected)")
            do { _ = try renderAudio(url, settings: settings, to: exported); preconditionFailure("An export replaced a file") }
            catch let error as CocoaError { precondition(error.code == .fileWriteFileExists) }
        }.value
        print("PASS: export range, sample rate and existing files")

        guard PitchedPreviewPlayback.isAvailable else {
            // Also verify the product constructor fails before AVFAudio can
            // raise an uncaught Objective-C exception for missing components.
            do { _ = try PitchedPreviewPlayback(url: url); preconditionFailure("Missing Audio Units were accepted") }
            catch {}
            print("SKIP: native pitch DSP; required Apple Audio Units are unavailable in this session")
            if CommandLine.arguments.contains("--native-pitch") { exit(2) }
            return
        }
        // Keep the phase-cancellation fixture: it exposed a real native DSP
        // failure. Controls distinguish stereo phase handling from rate/pitch.
        for (name, channels, sign) in [("mono", 1, Float(1)), ("stereo", 2, Float(1)), ("antiphase", 2, Float(-1))] {
            let tone = root.appendingPathComponent("pitch-\(name).wav")
            try await Task.detached {
                let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: AVAudioChannelCount(channels))!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000)!
                buffer.frameLength = buffer.frameCapacity
                for frame in 0..<Int(buffer.frameLength) {
                    let sample = Float(0.25 * sin(Double(frame) * 2 * .pi * 750 / 48000))
                    buffer.floatChannelData![0][frame] = sample
                    if channels == 2 { buffer.floatChannelData![1][frame] = sample * sign }
                }
                let output = try AVAudioFile(forWriting: tone, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48000, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16])
                try output.write(from: buffer)
            }.value
            let originalTone = try Data(contentsOf: tone)
            try nativePitch(tone, channels: channels, pitch: 1200, rate: 0.5)
            if sign == -1 { try nativePitch(tone, channels: channels, pitch: -1200, rate: 2) }
            if channels == 1 { try await nativeGain(tone) }
            let afterTone = try Data(contentsOf: tone)
            precondition(afterTone == originalTone, "Pitch audition changed source audio")
        }
        try await Task.detached { try soloChannels(root) }.value
    }

    /// Six microphones, each with its own tone, heard and exported one by one.
    private nonisolated static func soloChannels(_ root: URL) throws {
        let url = root.appendingPathComponent("six.wav")
        do {
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 6)!
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000)!
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<6 {
                for frame in 0..<96000 { buffer.floatChannelData![channel][frame] = Float(0.4 * sin(Double(frame) * 2 * .pi * tone(channel) / 48000)) }
            }
            var settings = format.settings
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMIsNonInterleaved] = false
            try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false).write(from: buffer)
        }
        precondition(readChannelNames(of: url, count: 6).count == 6 && readChannelNames(of: url, count: 1).isEmpty)
        do { _ = try PitchedPreviewPlayback(url: url, channel: 6, offline: true); preconditionFailure("A missing channel was accepted") } catch {}
        let player = try PitchedPreviewPlayback(url: url, channel: 4, offline: true)
        player.volume = 1
        precondition(player.play())
        for channel in [4, 1] {
            player.soloChannel = channel
            let heard = try render(player, channels: 1, blocks: 6)[0].suffix(12_000)
            precondition(player.soloChannel == channel && abs(frequency(heard) - tone(channel)) < 10, "\(frequency(heard)) Hz")
            precondition(abs((heard.max() ?? 0) - 0.4) < 0.03, "Solo changed the level: \(heard.max() ?? 0)")
        }
        player.stop()
        for (rate, semitones) in [(1.0, 0), (1.0, 12)] {
            let output = root.appendingPathComponent("solo \(semitones).wav")
            _ = try renderAudio(url, settings: RenderSettings(rate: rate, semitones: semitones, channel: 3), to: output)
            let file = try AVAudioFile(forReading: output)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96000)!
            try file.read(into: buffer)
            let heard = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))[24_000..<72_000]
            precondition(file.processingFormat.channelCount == 1 && file.length == 96000)
            precondition(abs(frequency(heard) - tone(3) * pow(2, Double(semitones) / 12)) < 10, "\(frequency(heard)) Hz")
        }
        print("PASS: single channels of a six-channel file in the preview and in exports")
    }

    private nonisolated static func tone(_ channel: Int) -> Double { Double(channel + 1) * 200 }
    private nonisolated static func frequency(_ samples: ArraySlice<Float>) -> Double {
        Double(zip(samples, samples.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count) * 48000 / Double(samples.count)
    }

    @MainActor
    private static func wait(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        precondition(condition(), "Timed out waiting for spectrum work")
    }

    /// Inspect rendered native samples, independently of speaker hardware or
    /// controller state, after the time-pitch unit's startup latency has passed.
    private static func nativePitch(_ url: URL, channels: Int, pitch: Float, rate: Float) throws {
        let player = try PitchedPreviewPlayback(url: url, offline: true)
        player.volume = 0.25
        player.pitch = pitch
        player.rate = rate
        precondition(player.play())
        let samples = try render(player, channels: channels, blocks: 12)
        let expectedFrequency = 750 * pow(2, Double(pitch) / 1200)
        var frequencies: [Double] = []
        for channel in samples {
            let middle = channel[16384..<32768]
            let crossings = zip(middle, middle.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
            let frequency = Double(crossings) * 48000 / Double(middle.count)
            precondition(abs(frequency - expectedFrequency) < 25,
                         "\(url.lastPathComponent): expected \(expectedFrequency) Hz at rate \(rate), got \(frequency)")
            precondition(channel.allSatisfy { $0.isFinite && abs($0) <= 1 }, "Pitch output clipped or contained invalid PCM")
            frequencies.append(frequency)
        }
        let expectedTime = Double(samples[0].count) / 48000 * Double(rate)
        precondition(abs(player.currentTime - expectedTime) < 0.2, "Pitch audition lost its independent playback rate")
        player.pause()
        precondition(!player.isPlaying)
        player.currentTime = 1.5
        player.stop()
        precondition(player.currentTime == 0 && !player.isPlaying)
        print("PASS: \(url.lastPathComponent) native pitch=\(pitch), rate=\(rate), channel_frequencies=\(frequencies) Hz, finite output, seek and stop")
    }

    private static func nativeGain(_ url: URL) async throws {
        let player = try PitchedPreviewPlayback(url: url, offline: true)
        player.volume = 1
        precondition(player.play())

        func renderTone() throws -> ArraySlice<Float> {
            try render(player, channels: 1, blocks: 6)[0].suffix(8192)
        }
        func rms(_ samples: ArraySlice<Float>) -> Float {
            sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        }

        let unity = rms(try renderTone())
        precondition(unity > 0.1)
        player.volume = 2
        let boosted = rms(try renderTone())
        precondition(abs(boosted / unity - 2) < 0.05, "Preview dropped normalization gain above unity")

        player.setVolume(8, fadeDuration: 0.08)
        try await Task.sleep(for: .milliseconds(120))
        let limited = try renderTone()
        precondition(limited.allSatisfy { $0.isFinite && abs($0) <= 1 })
        precondition(limited.contains { abs($0) > 0.8 }, "Peak limiter never received the boosted signal")

        player.setVolume(0.5, fadeDuration: 0.08)
        try await Task.sleep(for: .milliseconds(120))
        let attenuated = rms(try renderTone())
        precondition(abs(attenuated / unity - 0.5) < 0.05, "Fading below unity retained a stale boost")
        print("PASS: native preview applies above-unity gain, limits peaks and fades back below unity")
    }

    private nonisolated static func render(_ player: PitchedPreviewPlayback, channels: Int, blocks: Int) throws -> [[Float]] {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: AVAudioChannelCount(channels))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var samples = [[Float]](repeating: [], count: channels)
        for _ in 0..<blocks {
            let status = try player.renderOffline(frames: buffer.frameCapacity, into: buffer)
            precondition(status == .success)
            for channel in 0..<channels {
                samples[channel].append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![channel], count: Int(buffer.frameLength)))
            }
        }
        return samples
    }
}
