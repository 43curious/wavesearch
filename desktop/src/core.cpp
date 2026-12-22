#include "core.h"

#include <QDir>

namespace core {

QString lastError()
{
    const char *message = ws_last_error_message();
    return message ? QString::fromUtf8(message) : QString();
}

QByteArray nativePath(const QString &path)
{
    return QDir::toNativeSeparators(path).toUtf8();
}

static QString fullPath(int fileId)
{
    uint64_t required = 0;
    if (ws_file_path_v1(fileId, nullptr, 0, &required) != -2 || required < 2 || required > 64 * 1024)
        return {};
    QByteArray buffer(qsizetype(required), '\0');
    if (ws_file_path_v1(fileId, buffer.data(), required, &required) != 1) return {};
    return QString::fromUtf8(buffer.constData());
}

SoundFile soundFile(const WSResult &row)
{
    SoundFile file{row.file_id, row.folder_id, row.duration_ms, row.content_hash, {}, QString::fromUtf8(row.name)};
    // WSResult truncates long paths; the catalog keeps the complete one.
    if (qstrnlen(row.path, sizeof(row.path)) >= sizeof(row.path) - 1) file.path = fullPath(row.file_id);
    if (file.path.isEmpty()) file.path = QString::fromUtf8(row.path);
    return file;
}

} // namespace core

SerialWorker::SerialWorker() : context_(new QObject)
{
    context_->moveToThread(&thread_);
    QObject::connect(&thread_, &QThread::finished, context_, &QObject::deleteLater);
    // The core's scan and decode paths assume more than a 512 KiB worker stack.
    thread_.setStackSize(8 * 1024 * 1024);
    thread_.start();
}

SerialWorker::~SerialWorker()
{
    drain();
    thread_.quit();
    thread_.wait();
}

void SerialWorker::post(std::function<void()> work)
{
    QMetaObject::invokeMethod(context_, std::move(work), Qt::QueuedConnection);
}

void SerialWorker::drain()
{
    QMetaObject::invokeMethod(context_, [] {}, Qt::BlockingQueuedConnection);
}
