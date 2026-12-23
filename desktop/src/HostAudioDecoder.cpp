#include "HostAudioDecoder.hpp"

#include <QAudioBuffer>
#include <QAudioDecoder>
#include <QAudioFormat>
#include <QEventLoop>
#include <QTimer>
#include <QUrl>
#include <cmath>

namespace ws::ui {

DecodedPcm decodeCompressedAudio(const QString& filePath, int maxSeconds) {
    DecodedPcm out;

    QAudioDecoder decoder;
    QAudioFormat target;
    target.setSampleFormat(QAudioFormat::Float);
    decoder.setAudioFormat(target);
    decoder.setSource(QUrl::fromLocalFile(filePath));

    QEventLoop loop;
    QTimer timeout;
    timeout.setSingleShot(true);
    timeout.setInterval(60 * 1000);

    bool failed = false;
    QObject::connect(&timeout, &QTimer::timeout, &loop, [&] {
        failed = true;
        out.error = QStringLiteral("DecodeTimedOut");
        decoder.stop();
        loop.quit();
    });

    QObject::connect(&decoder, &QAudioDecoder::bufferReady, &loop, [&] {
        const QAudioBuffer buf = decoder.read();
        if (!buf.isValid() || buf.frameCount() <= 0) return;
        const auto fmt = buf.format();
        if (fmt.sampleFormat() != QAudioFormat::Float || fmt.channelCount() <= 0 || fmt.sampleRate() <= 0) {
            failed = true;
            out.error = QStringLiteral("UnsupportedAudioFormat");
            decoder.stop();
            loop.quit();
            return;
        }
        if (out.channels == 0) {
            out.channels = static_cast<uint32_t>(fmt.channelCount());
            out.sampleRate = static_cast<uint32_t>(fmt.sampleRate());
        } else if (out.channels != static_cast<uint32_t>(fmt.channelCount()) ||
                   out.sampleRate != static_cast<uint32_t>(fmt.sampleRate())) {
            failed = true;
            out.error = QStringLiteral("FormatChangedMidStream");
            decoder.stop();
            loop.quit();
            return;
        }

        const int64_t limitFrames = static_cast<int64_t>(out.sampleRate) * std::max(1, maxSeconds);
        if (out.frames + buf.frameCount() > limitFrames) {
            failed = true;
            out.error = QStringLiteral("AudioDurationLimit");
            decoder.stop();
            loop.quit();
            return;
        }

        const auto* samples = buf.constData<float>();
        const size_t count = static_cast<size_t>(buf.frameCount()) * out.channels;
        out.interleaved.reserve(out.interleaved.size() + count);
        for (size_t i = 0; i < count; ++i) {
            const float s = samples[i];
            out.interleaved.push_back(std::isfinite(s) ? s : 0.0f);
        }
        out.frames += buf.frameCount();
    });

    QObject::connect(&decoder, &QAudioDecoder::finished, &loop, &QEventLoop::quit);
    QObject::connect(&decoder, QOverload<QAudioDecoder::Error>::of(&QAudioDecoder::error),
                     &loop, [&](QAudioDecoder::Error) {
                         failed = true;
                         out.error = decoder.errorString().isEmpty()
                             ? QStringLiteral("HostDecodeFailed")
                             : decoder.errorString();
                         loop.quit();
                     });

    timeout.start();
    decoder.start();
    loop.exec();
    timeout.stop();

    if (failed || out.frames <= 0 || out.channels == 0 || out.sampleRate == 0) {
        if (out.error.isEmpty()) out.error = QStringLiteral("EmptyAudio");
        out.interleaved.clear();
        out.frames = 0;
    }
    return out;
}

} // namespace ws::ui
