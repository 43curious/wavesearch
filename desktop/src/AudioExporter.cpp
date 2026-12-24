#include "AudioExporter.hpp"

#include "CoreText.hpp"
#include "Pcm.hpp"
#include "PitchShift.hpp"

#include <QCoreApplication>
#include <QFileInfo>
#include <algorithm>
#include <cmath>
#include <limits>

namespace ws::ui {

namespace {
// 512 MiB of Float32: about 23 minutes of 48 kHz stereo.
constexpr size_t kPitchSampleLimit = 128 * 1024 * 1024;

QString text(const char* source) {
    return QCoreApplication::translate("Export", source);
}

/// Owns one core writer and gives the file the first free name.
class WavFile {
public:
    ~WavFile() { ws_export_destroy(writer_); }

    bool create(const RenderJob& job, const RenderSettings& settings, const QString& folder, const PcmInfo& info) {
        const QByteArray source = nativePath(job.source);
        WSExportOptions options{};
        options.struct_size = sizeof(options);
        options.sample_rate = static_cast<uint32_t>(info.sampleRate);
        options.channels = static_cast<uint32_t>(info.channels);
        options.bits = static_cast<uint32_t>(settings.bits);
        options.fade_in_seconds = settings.fadeInSeconds;
        options.fade_out_seconds = settings.fadeOutSeconds;
        options.source_path = source.constData();
        options.source_start_seconds = job.startSeconds;
        for (int attempt = 1; attempt < 10'000; ++attempt) {
            path = attempt == 1 ? QStringLiteral("%1/%2.wav").arg(folder, job.name)
                                : QStringLiteral("%1/%2 %3.wav").arg(folder, job.name).arg(attempt);
            if (QFileInfo::exists(path)) continue;
            if (ws_export_create_v1(nativePath(path).constData(), &options, &writer_) == 0) return true;
            error = lastError();
            if (error != QLatin1String("PathAlreadyExists")) return false;
        }
        return false;
    }
    bool write(const float* samples, qint64 frames) {
        if (ws_export_write_v1(writer_, samples, static_cast<uint64_t>(frames)) == 0) return true;
        error = lastError();
        return false;
    }
    bool finish(quint64& clipped) {
        uint64_t count = 0;
        if (ws_export_finish_v1(writer_, &count) != 0) {
            error = lastError();
            return false;
        }
        clipped = count;
        return true;
    }

    QString path;
    QString error;

private:
    void* writer_ = nullptr;
};
} // namespace

RenderResult renderAudio(const RenderJob& job, const RenderSettings& settings, const QString& folder,
                         const std::function<bool()>& cancelled) {
    const bool changesSound = settings.speed != 1.0 || settings.semitones != 0.0;
    PcmInfo format;
    if (settings.sampleRate > 0) {
        const auto probe = decodePcm(job.source, [&](const float*, qint64, const PcmInfo& info) { format = info; return false; }, cancelled);
        if (format.channels == 0) return {{}, probe.error, 0};
        format.sampleRate = settings.sampleRate;
    }
    WavFile file;
    std::vector<float> range;
    QString problem;
    qint64 position = 0;
    bool complete = false;
    std::vector<float> single;
    auto decoded = decodePcm(job.source, [&](const float* samples, qint64 frames, const PcmInfo& source) {
        PcmInfo info = source;
        if (settings.channel >= info.channels) {
            problem = text("The sound does not have this channel");
            return false;
        }
        if (settings.channel >= 0) {
            single.resize(static_cast<size_t>(frames));
            for (size_t frame = 0; frame < single.size(); ++frame) single[frame] = samples[frame * static_cast<size_t>(source.channels) + static_cast<size_t>(settings.channel)];
            samples = single.data();
            info.channels = 1;
        }
        const auto first = std::llround(job.startSeconds * info.sampleRate);
        const auto last = job.endSeconds > 0 ? std::llround(job.endSeconds * info.sampleRate) : std::numeric_limits<qint64>::max();
        const qint64 from = std::clamp<qint64>(first - position, 0, frames), to = std::clamp<qint64>(last - position, 0, frames);
        position += frames;
        if (from < to) {
            const float* begin = samples + from * info.channels;
            if (changesSound) {
                const auto count = static_cast<size_t>((to - from) * info.channels);
                if (range.size() + count > kPitchSampleLimit) {
                    problem = text("The sound is too long to change its speed or pitch");
                    return false;
                }
                range.insert(range.end(), begin, begin + count);
            } else if ((file.path.isEmpty() && !file.create(job, settings, folder, info)) || !file.write(begin, to - from)) {
                problem = file.error;
                return false;
            }
        }
        complete = position >= last;
        return !complete;
    }, cancelled, settings.sampleRate > 0 ? &format : nullptr);
    if (!problem.isEmpty()) return {{}, problem, 0};
    if (decoded.status == DecodeStatus::Failed) return {{}, decoded.error, 0};
    if (decoded.status == DecodeStatus::Cancelled && !complete) return {{}, text("Export canceled"), 0};
    if (settings.channel >= 0) decoded.info.channels = 1;
    if (changesSound) {
        const auto rendered = changeSpeedAndPitch(range, decoded.info.channels, settings.speed, settings.semitones, cancelled);
        if (rendered.empty()) return {{}, cancelled() ? text("Export canceled") : text("The sound could not be rendered"), 0};
        const auto channels = static_cast<size_t>(decoded.info.channels);
        if (!file.create(job, settings, folder, decoded.info) ||
            !file.write(rendered.data(), static_cast<qint64>(rendered.size() / channels))) return {{}, file.error, 0};
    }
    if (file.path.isEmpty()) return {{}, text("The range contains no audio"), 0};
    RenderResult result;
    if (!file.finish(result.clipped)) return {{}, file.error, 0};
    result.path = file.path;
    return result;
}

void AudioExporter::start(std::vector<RenderJob> jobs, const RenderSettings& settings, const QString& folder) {
    if (running_ || jobs.empty()) return;
    running_ = std::make_shared<std::atomic<bool>>(false);
    worker_.post([this, token = running_, jobs = std::move(jobs), settings, folder] {
        const int total = static_cast<int>(jobs.size());
        int exported = 0;
        quint64 clipped = 0;
        QString error;
        for (int index = 0; index < total && !token->load(); ++index) {
            QMetaObject::invokeMethod(this, [this, index, total] { emit progressed(index + 1, total); });
            const auto result = renderAudio(jobs[static_cast<size_t>(index)], settings, folder, [&] { return token->load(); });
            if (!result.path.isEmpty()) ++exported;
            else if (error.isEmpty()) error = result.error;
            clipped += result.clipped;
        }
        QMetaObject::invokeMethod(this, [=, this] {
            running_.reset();
            emit finished(exported, total, error, clipped);
        });
    });
}

void AudioExporter::cancel() {
    if (running_) running_->store(true);
}

} // namespace ws::ui
