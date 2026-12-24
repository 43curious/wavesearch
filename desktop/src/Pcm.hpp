// Blocking PCM decoding through Qt Multimedia's bundled FFmpeg.
#pragma once
#include <QString>
#include <functional>
#include <vector>

namespace ws::ui {

struct PcmInfo {
    int channels = 0;
    int sampleRate = 0;
    qint64 frames = 0;
};

enum class DecodeStatus { Ok, Cancelled, Failed };

struct DecodeResult {
    DecodeStatus status = DecodeStatus::Failed;
    PcmInfo info;
    QString error;
};

using PcmCancelled = std::function<bool()>;
// Interleaved Float32. Return false to stop early, which reports Cancelled.
using PcmSink = std::function<bool(const float *samples, qint64 frames, const PcmInfo &info)>;

// `convertTo` asks the decoder for another sample rate; its channels must match the file's.
DecodeResult decodePcm(const QString &path, const PcmSink &sink, const PcmCancelled &cancelled, const PcmInfo *convertTo = nullptr);

// The core wants exact frame counts up front, but compressed headers only
// estimate them. PcmClip decodes once to count, keeps short audio in memory and
// decodes longer files a second time when replayed.
class PcmClip {
public:
    static constexpr qsizetype defaultSampleLimit = 16 * 1024 * 1024; // 64 MiB
    DecodeResult open(const QString &path, const PcmCancelled &cancelled, qsizetype sampleLimit = defaultSampleLimit);
    const PcmInfo &info() const { return info_; }
    // Empty when the clip exceeded the sample limit.
    const std::vector<float> &samples() const { return samples_; }
    DecodeResult replay(const PcmSink &sink, const PcmCancelled &cancelled) const;

private:
    QString path_;
    PcmInfo info_;
    std::vector<float> samples_;
};

} // namespace ws::ui
