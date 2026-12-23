#pragma once

#include <QString>
#include <cstdint>
#include <vector>

namespace ws::ui {

struct DecodedPcm {
    std::vector<float> interleaved;
    int64_t frames = 0;
    uint32_t channels = 0;
    uint32_t sampleRate = 0;
    QString error;
};

/// Decodes a compressed audio file (MP3, FLAC, Ogg, M4A, ...) into interleaved
/// Float32 PCM using Qt 6 Multimedia's native backend (GStreamer/FFmpeg on
/// Linux, Media Foundation/FFmpeg on Windows). Call only on a worker thread.
DecodedPcm decodeCompressedAudio(const QString& filePath, int maxSeconds = 600);

} // namespace ws::ui
