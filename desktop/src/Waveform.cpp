#include "Waveform.hpp"

#include "CoreText.hpp"

#include <QDateTime>
#include <QFileInfo>
#include <algorithm>
#include <array>
#include <cmath>

namespace ws::ui {
namespace {

struct AnalyzerDeleter { void operator()(WSWaveformAnalyzer *a) const { ws_waveform_analyzer_destroy(a); } };
struct ResultDeleter { void operator()(WSWaveformResult *r) const { ws_waveform_result_destroy(r); } };
using AnalyzerPtr = std::unique_ptr<WSWaveformAnalyzer, AnalyzerDeleter>;
using ResultPtr = std::unique_ptr<WSWaveformResult, ResultDeleter>;

WaveformPtr toWaveform(const WSWaveformResult *result)
{
    WSWaveformResultInfo info{};
    info.struct_size = sizeof(info);
    info.version = WS_WAVEFORM_RESULT_INFO_VERSION;
    if (ws_waveform_result_info_v1(result, &info) != WS_WAVEFORM_OK) return nullptr;
    const uint32_t *counts = info.level_bucket_counts;
    const uint32_t levels = std::min(info.level_count, WS_WAVEFORM_MAX_LEVELS);
    if (levels == 0 || info.rendered_channel_count == 0) return nullptr;
    const auto finest = uint32_t(std::max_element(counts, counts + levels) - counts);

    auto waveform = std::make_shared<Waveform>();
    waveform->channels = int(info.rendered_channel_count);
    waveform->buckets = int(counts[finest]);
    waveform->peaks.resize(size_t(waveform->channels) * size_t(waveform->buckets));
    uint64_t required = 0;
    if (ws_waveform_result_copy_level_v1(result, finest, waveform->peaks.data(), waveform->peaks.size(), &required) != WS_WAVEFORM_OK)
        return nullptr;
    if (info.flags & WS_WAVEFORM_RESULT_LUFS_VALID && std::isfinite(info.integrated_lufs)) waveform->lufs = info.integrated_lufs;
    if (info.flags & WS_WAVEFORM_RESULT_SAMPLE_PEAK_VALID && std::isfinite(info.sample_peak_dbfs)) waveform->samplePeak = info.sample_peak_dbfs;
    return waveform;
}

QByteArray serialize(const WSWaveformResult *result, uint32_t tier)
{
    uint64_t size = 0;
    if (ws_waveform_result_serialize_wvt3_v1(result, tier, nullptr, 0, &size) != WS_WAVEFORM_OK || size == 0) return {};
    QByteArray bytes(qsizetype(size), Qt::Uninitialized);
    if (ws_waveform_result_serialize_wvt3_v1(result, tier, reinterpret_cast<uint8_t *>(bytes.data()), size, &size) != WS_WAVEFORM_OK) return {};
    return bytes;
}

// The catalog keeps nanosecond mtimes. Qt reads milliseconds, which is enough
// to notice an edit since the scan; the stored value stays authoritative.
bool matchesSource(const WSFileIdentity &identity, const QString &path)
{
    const QFileInfo source(path);
    return identity.file_size >= 0 && source.size() == identity.file_size
        && source.lastModified().toMSecsSinceEpoch() == identity.mtime_ns / 1'000'000;
}

} // namespace

WaveformPtr cachedWaveform(int fileId, bool detailedOnly)
{
    for (const uint32_t tier : {WS_WAVEFORM_TIER_DETAILED, WS_WAVEFORM_TIER_UNIVERSAL}) {
        if (detailedOnly && tier != WS_WAVEFORM_TIER_DETAILED) break;
        const int64_t size = ws_waveform_tier_size(fileId, tier);
        if (size <= 0) continue;
        std::vector<uint8_t> bytes(static_cast<size_t>(size));
        if (ws_waveform_tier_load(fileId, tier, bytes.data(), bytes.size()) != 0) continue;
        WSWaveformResult *raw = nullptr;
        if (ws_waveform_result_deserialize_wvt3_v1(bytes.data(), bytes.size(), &raw) != WS_WAVEFORM_OK) continue;
        const ResultPtr result(raw);
        if (auto waveform = toWaveform(result.get())) {
            ws_waveform_tier_touch(fileId, tier);
            return waveform;
        }
    }
    return nullptr;
}

WaveformOutcome analyzeWaveform(int fileId, const QString &path, bool detailed, const PcmCancelled &cancelled)
{
    WSFileIdentity identity{};
    identity.struct_size = sizeof(identity);
    const bool cacheable = fileId > 0 && ws_file_identity_v1(fileId, &identity) == 0 && matchesSource(identity, path);

    PcmClip clip;
    DecodeResult decoded = clip.open(path, cancelled);
    if (decoded.status != DecodeStatus::Ok) return {decoded.status, nullptr, decoded.error};

    WSWaveformAnalyzerConfig config{};
    config.struct_size = sizeof(config);
    config.version = WS_WAVEFORM_ANALYZER_ABI_VERSION;
    config.purpose = detailed ? WS_WAVEFORM_PURPOSE_DETAILED_4096 : WS_WAVEFORM_PURPOSE_UNIVERSAL_512;
    config.flags = clip.info().sampleRate >= int(WS_WAVEFORM_MIN_LOUDNESS_SAMPLE_RATE) ? WS_WAVEFORM_ANALYZE_LOUDNESS : 0;
    config.backend = WS_WAVEFORM_BACKEND_AUTO;
    config.sample_rate = clip.info().sampleRate;
    config.total_frames = uint64_t(clip.info().frames);
    config.channel_count = uint32_t(clip.info().channels);
    config.source_file_size = identity.file_size;
    config.source_mtime_ns = identity.mtime_ns;
    config.source_content_hash = identity.content_hash;
    WSWaveformAnalyzer *rawAnalyzer = nullptr;
    if (ws_waveform_analyzer_create_v1(&config, &rawAnalyzer) != WS_WAVEFORM_OK) return {DecodeStatus::Failed, nullptr, lastError()};
    const AnalyzerPtr analyzer(rawAnalyzer);

    QString coreError;
    decoded = clip.replay([&](const float *samples, qint64 frames, const PcmInfo &info) {
        WSWaveformPCMBuffer buffer{};
        buffer.struct_size = sizeof(buffer);
        buffer.version = WS_WAVEFORM_PCM_BUFFER_VERSION;
        buffer.layout = WS_PCM_LAYOUT_INTERLEAVED;
        buffer.channel_count = uint32_t(info.channels);
        buffer.frame_count = uint64_t(frames);
        buffer.interleaved = samples;
        if (ws_waveform_analyzer_push_v1(analyzer.get(), &buffer) == WS_WAVEFORM_OK) return true;
        coreError = lastError();
        return false;
    }, cancelled);
    if (!coreError.isEmpty()) return {DecodeStatus::Failed, nullptr, coreError};
    if (decoded.status != DecodeStatus::Ok) return {decoded.status, nullptr, decoded.error};

    WSWaveformResult *rawResult = nullptr;
    if (ws_waveform_analyzer_finish_v1(analyzer.get(), &rawResult) != WS_WAVEFORM_OK) return {DecodeStatus::Failed, nullptr, lastError()};
    const ResultPtr result(rawResult);
    auto waveform = toWaveform(result.get());
    if (!waveform) return {DecodeStatus::Failed, nullptr, lastError()};

    if (cacheable && matchesSource(identity, path)) {
        const QByteArray universal = serialize(result.get(), WS_WAVEFORM_TIER_UNIVERSAL);
        const QByteArray fine = detailed ? serialize(result.get(), WS_WAVEFORM_TIER_DETAILED) : QByteArray();
        if (!universal.isEmpty())
            ws_waveform_tiers_store(fileId, identity.content_hash, identity.file_size, identity.mtime_ns, WS_WAVEFORM_CODEC_VERSION,
                                    reinterpret_cast<const uint8_t *>(universal.constData()), uint64_t(universal.size()),
                                    fine.isEmpty() ? nullptr : reinterpret_cast<const uint8_t *>(fine.constData()), uint64_t(fine.size()));
    }
    return {DecodeStatus::Ok, waveform, {}};
}

QImage analyzeSpectrogram(const QString &path, const PcmCancelled &cancelled)
{
    constexpr int window = 1024; // The largest the core accepts.
    constexpr int bins = window / 2 + 1;
    PcmClip clip;
    if (clip.open(path, cancelled).status != DecodeStatus::Ok) return {};
    const PcmInfo &info = clip.info();
    if (info.channels > 32 || info.sampleRate <= 80) return {};
    const int columns = int(std::clamp<qint64>(info.frames / 256, 1, 1200));
    QImage image(columns, kSpectrogramRows, QImage::Format_Grayscale8);
    image.fill(0);

    // Which bin each row shows; fixed for the whole image.
    std::array<int, kSpectrogramRows> rowBins;
    const double nyquist = info.sampleRate / 2.0, lowest = 40.0;
    for (int row = 0; row < kSpectrogramRows; ++row) {
        const double position = 1.0 - double(row) / (kSpectrogramRows - 1);
        const double hertz = lowest * std::pow(nyquist / lowest, position);
        rowBins[size_t(row)] = std::clamp(int(std::lround(hertz / nyquist * (bins - 1))), 0, bins - 1);
    }

    const int frames = int(std::min<qint64>(window, info.frames));
    const auto start = [&](int column) {
        return std::clamp<qint64>(qint64((column + 0.5) * double(info.frames) / columns) - frames / 2, 0, info.frames - frames);
    };
    std::vector<float> held; // interleaved, from heldStart onwards
    qint64 heldStart = 0;
    int column = 0;
    std::vector<std::vector<float>> planes(size_t(info.channels), std::vector<float>(size_t(frames)));
    std::vector<const float *> pointers;
    for (const auto &plane : planes) pointers.push_back(plane.data());
    std::array<float, bins> levels;
    const DecodeResult decoded = clip.replay([&](const float *samples, qint64 count, const PcmInfo &) {
        held.insert(held.end(), samples, samples + count * info.channels);
        const qint64 heldEnd = heldStart + qint64(held.size()) / info.channels;
        for (; column < columns && start(column) + frames <= heldEnd; ++column) {
            const float *source = held.data() + (start(column) - heldStart) * info.channels;
            for (int frame = 0; frame < frames; ++frame)
                for (int channel = 0; channel < info.channels; ++channel)
                    planes[size_t(channel)][size_t(frame)] = source[frame * info.channels + channel];
            if (ws_spectrum_column_v1(pointers.data(), uint32_t(info.channels), uint32_t(frames), levels.data(), bins) != 0) return false;
            for (int row = 0; row < kSpectrogramRows; ++row)
                image.scanLine(row)[column] = uchar(std::lround(std::clamp((levels[size_t(rowBins[size_t(row)])] + 100.0f) * 2.55f, 0.0f, 255.0f)));
        }
        const qint64 keep = column < columns ? std::min(start(column), heldEnd) : heldEnd;
        held.erase(held.begin(), held.begin() + (keep - heldStart) * info.channels);
        heldStart = keep;
        return true;
    }, cancelled);
    return decoded.status == DecodeStatus::Ok ? image : QImage();
}

} // namespace ws::ui
