import AudioToolbox
@preconcurrency import AVFoundation
import WaveSearchKit

/// One name for each channel of a sound, empty where the file has none.
nonisolated func readChannelNames(of url: URL, count: Int) -> [String] {
    guard count > 1 else { return [] }
    var names: [String] = []
    if let text = url.path.withCString({ ws_channel_names_v1($0) }) {
        names = (try? JSONDecoder().decode([String].self, from: Data(String(cString: text).utf8))) ?? []
        ws_selects_json_free_v1(text)
    }
    return names.count == count ? names : Array(repeating: "", count: count)
}

/// "2 · Lav 1", or only the number.
nonisolated func channelTitle(_ channel: Int, in names: [String]) -> String {
    let number = (channel + 1).formatted()
    guard names.indices.contains(channel), !names[channel].isEmpty else { return String(localized: "Channel \(number)") }
    return "\(number) · \(names[channel])"
}

/// Routes one channel of any layout to a mono output while audio streams through.
nonisolated final class ChannelMatrix {
    let unit: AVAudioUnit
    private let channels: Int

    static let component = AudioComponentDescription(componentType: kAudioUnitType_Mixer, componentSubType: kAudioUnitSubType_MatrixMixer,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)

    /// Waits for the system to load the mixer, so never call it on the main actor.
    init(channels: Int) throws {
        final class Loaded: @unchecked Sendable { var unit: AVAudioUnit? }
        let loaded = Loaded(), ready = DispatchSemaphore(value: 0)
        AVAudioUnit.instantiate(with: Self.component) { unit, _ in
            loaded.unit = unit
            ready.signal()
        }
        guard ready.wait(timeout: .now() + 5) == .success, let unit = loaded.unit else { throw CocoaError(.featureUnsupported) }
        self.unit = unit
        self.channels = channels
    }

    /// Call once the engine has connected and prepared the unit.
    func solo(_ channel: Int) throws {
        try set(kMatrixMixerParam_Enable, kAudioUnitScope_Input, 0, 1)
        try set(kMatrixMixerParam_Enable, kAudioUnitScope_Output, 0, 1)
        try set(kMatrixMixerParam_Volume, kAudioUnitScope_Global, .max, 1)
        try set(kMatrixMixerParam_Volume, kAudioUnitScope_Output, 0, 1)
        for input in 0..<channels {
            try set(kMatrixMixerParam_Volume, kAudioUnitScope_Input, AudioUnitElement(input), 1)
            // A crosspoint: the input channel above, the only output below.
            try set(kMatrixMixerParam_Volume, kAudioUnitScope_Global, AudioUnitElement(input) << 16, input == channel ? 1 : 0)
        }
    }

    private func set(_ parameter: AudioUnitParameterID, _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: Float) throws {
        let status = AudioUnitSetParameter(unit.audioUnit, parameter, scope, element, value, 0)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
