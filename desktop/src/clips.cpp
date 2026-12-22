#include "clips.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QSaveFile>
#include <QUuid>
#include <QtEndian>
#include <algorithm>
#include <cmath>

namespace clips {
namespace {

QString text(const char *message) { return QCoreApplication::translate("Clips", message); }

QByteArray wavHeader(const PcmInfo &info, quint32 dataBytes)
{
    QByteArray header;
    auto u16 = [&](quint32 v) { const quint16 le = qToLittleEndian(quint16(v)); header.append(reinterpret_cast<const char *>(&le), 2); };
    auto u32 = [&](quint32 v) { const quint32 le = qToLittleEndian(v); header.append(reinterpret_cast<const char *>(&le), 4); };
    const auto channels = quint32(info.channels), rate = quint32(info.sampleRate);
    header.append("RIFF");
    u32(36 + dataBytes + (dataBytes & 1));
    header.append("WAVEfmt ");
    u32(16);
    u16(1); // integer PCM
    u16(channels);
    u32(rate);
    u32(rate * channels * 3);
    u16(channels * 3);
    u16(24);
    header.append("data");
    u32(dataBytes);
    return header;
}

QString uniqueName(const QString &directory, const SoundFile &file, const QString &marker, const QString &suffix)
{
    const QString base = QFileInfo(file.path).completeBaseName().left(80);
    const QString id = QUuid::createUuid().toString(QUuid::WithoutBraces);
    return directory + u'/' + base + marker + u'-' + id + (suffix.isEmpty() ? QString() : u'.' + suffix);
}

Export render(const SoundFile &file, qreal start, qreal end, const QString &path, const PcmCancelled &cancelled)
{
    PcmClip clip;
    DecodeResult decoded = clip.open(file.path, cancelled);
    if (decoded.status != DecodeStatus::Ok) return {{}, decoded.error};
    const PcmInfo info = clip.info();
    const qint64 first = std::clamp<qint64>(qint64(double(info.frames) * start), 0, info.frames - 1);
    const qint64 last = std::clamp<qint64>(qint64(std::ceil(double(info.frames) * end)), first + 1, info.frames);
    const qint64 bytes = (last - first) * info.channels * 3;
    if (bytes > 0xFFFF'0000LL) return {{}, text("The selection is too long for a WAV file")};

    QSaveFile output(path); // Appears only once complete.
    if (!output.open(QIODevice::WriteOnly)) return {{}, output.errorString()};
    output.write(wavHeader(info, quint32(bytes)));
    qint64 position = 0;
    QByteArray block;
    decoded = clip.replay([&](const float *samples, qint64 frames, const PcmInfo &) {
        const qint64 from = std::max(first, position), to = std::min(last, position + frames);
        if (from < to) {
            const float *cursor = samples + (from - position) * info.channels;
            const qint64 count = (to - from) * info.channels;
            block.resize(count * 3);
            for (qint64 i = 0; i < count; ++i) {
                const auto value = qint32(std::lround(std::clamp(double(cursor[i]) * 8388608.0, -8388608.0, 8388607.0)));
                block[i * 3] = char(value);
                block[i * 3 + 1] = char(value >> 8);
                block[i * 3 + 2] = char(value >> 16);
            }
            output.write(block);
        }
        position += frames;
        return true;
    }, cancelled);
    if (decoded.status != DecodeStatus::Ok || position != info.frames) return {{}, decoded.error};
    if (bytes & 1) output.write("\0", 1);
    if (!output.commit()) return {{}, output.errorString()};
    return {path, {}};
}

} // namespace

Export create(const SoundFile &file, qreal start, qreal end, const QString &directory, const PcmCancelled &cancelled)
{
    if (!QDir().mkpath(directory)) return {{}, text("The Exports folder could not be created")};
    if (start > 0 || end < 1) return render(file, start, end, uniqueName(directory, file, QStringLiteral("-selection"), QStringLiteral("wav")), cancelled);
    const QString path = uniqueName(directory, file, {}, QFileInfo(file.path).suffix());
    QFile source(file.path);
    if (!source.copy(path)) return {{}, source.errorString()};
    return {path, {}};
}

} // namespace clips
