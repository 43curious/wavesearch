#pragma once

#include "SerialWorker.hpp"

#include <QObject>
#include <QString>
#include <atomic>
#include <functional>
#include <memory>
#include <vector>

namespace ws::ui {

struct RenderSettings {
    double speed = 1.0;
    double semitones = 0.0;
    double fadeInSeconds = 0.0;
    double fadeOutSeconds = 0.0;
    int sampleRate = 0; // 0 keeps the file's own.
    int bits = 24;
    int channel = -1; // Writes only this one, as mono.
};

struct RenderJob {
    QString source;
    QString name; // Without an extension.
    double startSeconds = 0.0;
    double endSeconds = 0.0; // 0 renders to the end.
};

struct RenderResult {
    QString path; // Empty when it failed.
    QString error;
    quint64 clipped = 0;
};

/// Writes `job` to a new WAV in `folder` as it sounds in the preview. Blocking.
RenderResult renderAudio(const RenderJob& job, const RenderSettings& settings, const QString& folder,
                         const std::function<bool()>& cancelled);

/// Renders a list of sounds on its own thread.
class AudioExporter final : public QObject {
    Q_OBJECT

public:
    using QObject::QObject;
    ~AudioExporter() override { cancel(); }

    /// Ignored while an export runs.
    void start(std::vector<RenderJob> jobs, const RenderSettings& settings, const QString& folder);
    void cancel();
    bool isRunning() const { return running_ != nullptr; }

signals:
    void progressed(int current, int total);
    /// `error` is the first problem; the other sounds are still exported.
    void finished(int exported, int total, const QString& error, quint64 clipped);

private:
    std::shared_ptr<std::atomic<bool>> running_; // True once cancelled.
    SerialWorker worker_; // Drained before the rest goes away.
};

} // namespace ws::ui
