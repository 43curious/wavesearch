// Thin C++ ownership over the libwavesearch C API. Calls that touch the catalog
// block, so everything here except Query::cancel belongs on a worker thread.
#pragma once
#include <wavesearch.h>

#include <QObject>
#include <QString>
#include <QThread>
#include <QVector>
#include <functional>
#include <memory>

struct SoundFile {
    int id = 0;
    int folderId = 0;
    int durationMs = 0;
    qint64 contentHash = 0;
    QString path;
    QString name;
};

namespace core {

// Copy immediately on the thread whose call failed.
QString lastError();
// A UTF-8 path with native separators, as the core stores it.
QByteArray nativePath(const QString &path);
SoundFile soundFile(const WSResult &row);

// One logical request. cancel() is safe from any thread; shared ownership keeps
// the handle alive until both the worker call and every canceller are done.
class Query {
public:
    Query() : handle_(ws_query_create()) {}
    ~Query() { ws_query_destroy(handle_); }
    Query(const Query &) = delete;
    Query &operator=(const Query &) = delete;
    void cancel() { ws_query_cancel(handle_); }
    WSQueryRequest *get() const { return handle_; }

private:
    WSQueryRequest *handle_;
};
using QueryPtr = std::shared_ptr<Query>;

} // namespace core

// A thread that runs posted work in order. Destruction drains admitted work.
class SerialWorker {
public:
    SerialWorker();
    ~SerialWorker();
    void post(std::function<void()> work);
    void drain();

private:
    QThread thread_;
    QObject *context_;
};
