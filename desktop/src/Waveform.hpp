#pragma once

#include "Pcm.hpp"
#include "wavesearch.h"

#include <QImage>
#include <memory>
#include <optional>
#include <vector>

namespace ws::ui {

struct Waveform {
    int channels = 0;
    int buckets = 0;
    std::vector<WSWaveformPeak> peaks; // channel-major
    std::optional<double> lufs;
    std::optional<double> samplePeak;
};
using WaveformPtr = std::shared_ptr<const Waveform>;

struct WaveformOutcome {
    DecodeStatus status = DecodeStatus::Failed;
    WaveformPtr waveform;
    QString error;
};

/// The stored detailed tier, or the universal one, or null.
WaveformPtr cachedWaveform(int fileId, bool detailedOnly);

/// Decodes and analyzes a file, storing its tiers while the catalog identity
/// still matches the source.
WaveformOutcome analyzeWaveform(int fileId, const QString& path, bool detailed, const PcmCancelled& cancelled);

/// Rows of the spectrogram, spaced logarithmically from 40 Hz to Nyquist.
inline constexpr int kSpectrogramRows = 192;

/// Fills one Grayscale8 image (time across, high frequencies on top) with the
/// core's spectrum levels, 0 for -100 dBFS and 255 for full scale. Null when
/// the audio cannot be decoded.
QImage analyzeSpectrogram(const QString& path, const PcmCancelled& cancelled);

} // namespace ws::ui
