#include "Pcm.hpp"

#include <QAudioBuffer>
#include <QAudioDecoder>
#include <QCoreApplication>
#include <QEventLoop>
#include <QFileInfo>
#include <QTimer>
#include <QUrl>
#include <algorithm>

namespace ws::ui {
namespace {
constexpr qint64 chunkFrames = 32'768;

bool deliver(const float *samples, qint64 frames, const PcmInfo &info, const PcmSink &sink)
{
    for (qint64 done = 0; done < frames; done += chunkFrames) {
        if (!sink(samples + done * info.channels, std::min(chunkFrames, frames - done), info)) return false;
    }
    return true;
}
} // namespace

DecodeResult decodePcm(const QString &path, const PcmSink &sink, const PcmCancelled &cancelled, const PcmInfo *convertTo)
{
    DecodeResult result;
    if (!QFileInfo(path).isFile()) {
        result.error = QCoreApplication::translate("Audio", "The file is not available");
        return result;
    }

    QAudioDecoder decoder;
    QEventLoop loop;
    std::vector<float> converted;
    bool finished = false;
    auto stop = [&](DecodeStatus status, const QString &error = {}) {
        if (finished) return;
        finished = true;
        result.status = status;
        result.error = error;
        loop.quit();
    };

    QObject::connect(&decoder, &QAudioDecoder::bufferReady, &loop, [&] {
        while (!finished && decoder.bufferAvailable()) {
            if (cancelled()) return stop(DecodeStatus::Cancelled);
            const QAudioBuffer buffer = decoder.read();
            const QAudioFormat format = buffer.format();
            if (!buffer.isValid() || buffer.frameCount() == 0) continue;
            if (result.info.channels == 0) {
                result.info.channels = format.channelCount();
                result.info.sampleRate = format.sampleRate();
            } else if (result.info.channels != format.channelCount() || result.info.sampleRate != format.sampleRate()) {
                return stop(DecodeStatus::Failed, QCoreApplication::translate("Audio", "The audio format changes within the file"));
            }
            const float *samples = nullptr;
            if (format.sampleFormat() == QAudioFormat::Float) {
                samples = buffer.constData<float>();
            } else {
                converted.resize(size_t(buffer.sampleCount()));
                const char *source = buffer.constData<char>();
                for (qsizetype i = 0; i < buffer.sampleCount(); ++i)
                    converted[size_t(i)] = format.normalizedSampleValue(source + i * format.bytesPerSample());
                samples = converted.data();
            }
            result.info.frames += buffer.frameCount();
            if (!deliver(samples, buffer.frameCount(), result.info, sink)) return stop(DecodeStatus::Cancelled);
        }
    });
    QObject::connect(&decoder, &QAudioDecoder::finished, &loop, [&] {
        if (result.info.frames > 0) stop(DecodeStatus::Ok);
        else stop(DecodeStatus::Failed, QCoreApplication::translate("Audio", "The file contains no audio"));
    });
    QObject::connect(&decoder, qOverload<QAudioDecoder::Error>(&QAudioDecoder::error), &loop,
                     [&] { stop(DecodeStatus::Failed, decoder.errorString()); });
    QTimer poll;
    QObject::connect(&poll, &QTimer::timeout, &loop, [&] {
        if (cancelled()) stop(DecodeStatus::Cancelled);
    });
    poll.start(50);

    if (convertTo) {
        QAudioFormat format;
        format.setSampleRate(convertTo->sampleRate);
        format.setChannelCount(convertTo->channels);
        format.setSampleFormat(QAudioFormat::Float);
        decoder.setAudioFormat(format);
    }
    decoder.setSource(QUrl::fromLocalFile(path));
    decoder.start();
    if (!finished) loop.exec();
    decoder.stop();
    return result;
}

DecodeResult PcmClip::open(const QString &path, const PcmCancelled &cancelled, qsizetype sampleLimit)
{
    path_ = path;
    samples_.clear();
    bool fits = true;
    const DecodeResult result = decodePcm(path, [&](const float *samples, qint64 frames, const PcmInfo &info) {
        const auto count = size_t(frames * info.channels);
        fits = fits && samples_.size() + count <= size_t(sampleLimit);
        if (fits) samples_.insert(samples_.end(), samples, samples + count);
        else if (!samples_.empty()) std::vector<float>().swap(samples_);
        return true;
    }, cancelled);
    info_ = result.info;
    return result;
}

DecodeResult PcmClip::replay(const PcmSink &sink, const PcmCancelled &cancelled) const
{
    if (samples_.empty()) return decodePcm(path_, sink, cancelled);
    const bool complete = deliver(samples_.data(), info_.frames, info_,
        [&](const float *samples, qint64 frames, const PcmInfo &info) { return !cancelled() && sink(samples, frames, info); });
    return {complete ? DecodeStatus::Ok : DecodeStatus::Cancelled, info_, {}};
}

} // namespace ws::ui
