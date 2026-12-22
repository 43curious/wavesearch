#include "waveform.h"

#include "player.h"

#include <QDateTime>
#include <QFileInfo>
#include <QPainter>
#include <algorithm>
#include <cmath>

namespace waveforms {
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

WaveformPtr cached(int fileId, bool detailedOnly)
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

Outcome analyze(const SoundFile &file, bool detailed, const PcmCancelled &cancelled)
{
    WSFileIdentity identity{};
    identity.struct_size = sizeof(identity);
    const bool cacheable = file.id > 0 && ws_file_identity_v1(file.id, &identity) == 0 && matchesSource(identity, file.path);

    PcmClip clip;
    DecodeResult decoded = clip.open(file.path, cancelled);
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
    if (ws_waveform_analyzer_create_v1(&config, &rawAnalyzer) != WS_WAVEFORM_OK) return {DecodeStatus::Failed, nullptr, core::lastError()};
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
        coreError = core::lastError();
        return false;
    }, cancelled);
    if (!coreError.isEmpty()) return {DecodeStatus::Failed, nullptr, coreError};
    if (decoded.status != DecodeStatus::Ok) return {decoded.status, nullptr, decoded.error};

    WSWaveformResult *rawResult = nullptr;
    if (ws_waveform_analyzer_finish_v1(analyzer.get(), &rawResult) != WS_WAVEFORM_OK) return {DecodeStatus::Failed, nullptr, core::lastError()};
    const ResultPtr result(rawResult);
    auto waveform = toWaveform(result.get());
    if (!waveform) return {DecodeStatus::Failed, nullptr, core::lastError()};

    if (cacheable && matchesSource(identity, file.path)) {
        const QByteArray universal = serialize(result.get(), WS_WAVEFORM_TIER_UNIVERSAL);
        const QByteArray fine = detailed ? serialize(result.get(), WS_WAVEFORM_TIER_DETAILED) : QByteArray();
        if (!universal.isEmpty())
            ws_waveform_tiers_store(file.id, identity.content_hash, identity.file_size, identity.mtime_ns, WS_WAVEFORM_CODEC_VERSION,
                                    reinterpret_cast<const uint8_t *>(universal.constData()), uint64_t(universal.size()),
                                    fine.isEmpty() ? nullptr : reinterpret_cast<const uint8_t *>(fine.constData()), uint64_t(fine.size()));
    }
    return {DecodeStatus::Ok, waveform, {}};
}

} // namespace waveforms

WaveformItem::WaveformItem(QQuickItem *parent) : QQuickPaintedItem(parent)
{
    connect(this, &WaveformItem::changed, this, [this] { update(); });
}

void WaveformItem::showWaveformOf(QObject *player)
{
    const auto *source = qobject_cast<Player *>(player);
    waveform_ = source ? source->waveform() : nullptr;
    update();
}

void WaveformItem::paint(QPainter *painter)
{
    if (!waveform_ || waveform_->buckets == 0) return;
    const int columns = std::max(1, int(width()));
    const qreal lane = height() / waveform_->channels;
    for (int channel = 0; channel < waveform_->channels; ++channel) {
        const WSWaveformPeak *peaks = waveform_->peaks.data() + size_t(channel) * size_t(waveform_->buckets);
        const qreal middle = lane * (channel + 0.5);
        for (int x = 0; x < columns; ++x) {
            const int first = int(qint64(x) * waveform_->buckets / columns);
            const int last = std::max(first + 1, int(qint64(x + 1) * waveform_->buckets / columns));
            float low = 0, high = 0;
            for (int bucket = first; bucket < last; ++bucket) {
                low = std::min(low, peaks[bucket].minimum);
                high = std::max(high, peaks[bucket].maximum);
            }
            const qreal top = middle - std::min(high, 1.0f) * lane * 0.46;
            const qreal bottom = middle - std::max(low, -1.0f) * lane * 0.46;
            painter->fillRect(QRectF(x, top, 1, std::max<qreal>(1, bottom - top)),
                              qreal(x) / columns < progress_ ? playedColor_ : color_);
        }
    }
}
