#pragma once

#include <QObject>
#include <QThread>
#include <functional>

namespace ws::ui {

/// A thread that runs posted work in order. Destruction drains admitted work.
class SerialWorker {
public:
    SerialWorker() : context_(new QObject) {
        context_->moveToThread(&thread_);
        QObject::connect(&thread_, &QThread::finished, context_, &QObject::deleteLater);
        // The core's decode paths assume more than a 512 KiB worker stack.
        thread_.setStackSize(8 * 1024 * 1024);
        thread_.start();
    }
    ~SerialWorker() {
        drain();
        thread_.quit();
        thread_.wait();
    }
    SerialWorker(const SerialWorker&) = delete;
    SerialWorker& operator=(const SerialWorker&) = delete;

    void post(std::function<void()> work) {
        QMetaObject::invokeMethod(context_, std::move(work), Qt::QueuedConnection);
    }
    void drain() {
        QMetaObject::invokeMethod(context_, [] {}, Qt::BlockingQueuedConnection);
    }

private:
    QThread thread_;
    QObject* context_;
};

} // namespace ws::ui
