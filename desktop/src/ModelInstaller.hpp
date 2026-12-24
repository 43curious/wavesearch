#pragma once

#include <QObject>
#include <QString>
#include <QThread>
#include <QUrl>
#include <atomic>
#include <functional>
#include <memory>
#include <vector>

namespace ws::ui {

struct ModelArtifact {
    QString path; // Below the installation.
    QUrl url;
    QByteArray sha256;
    qint64 maximumBytes = 0;
};

/// Pinned downloads, shared with scripts/install-clap-model.sh.
struct ModelPlan {
    std::vector<ModelArtifact> files; // The runtime archive comes last.
    QString runtimeLibrary;
    QString runtimeVersion;

    /// Without files on a platform that ONNX Runtime does not support.
    static ModelPlan pinned();
};

/// Installs the optional semantic model under a data directory. Nothing is
/// downloaded until install() is called; every file is verified before one
/// rename puts the complete installation in place.
class ModelInstaller final : public QObject {
    Q_OBJECT

public:
    ModelInstaller(const QString& dataDir, ModelPlan plan, QObject* parent = nullptr);
    ~ModelInstaller() override;

    bool isSupported() const { return !plan_.files.empty(); }
    bool isBusy() const { return thread_ != nullptr; }
    bool isInstalled() const;
    void install();
    void cancel();
    /// Cancels and waits until the downloads and their folder are gone.
    void stop();

signals:
    /// `total` is zero while a step has no measurable progress.
    void progressed(const QString& step, qint64 bytes, qint64 total);
    /// Without an error when the installation is ready or was cancelled.
    void finished(bool installed, const QString& error);

private:
    /// Runs on its own thread. Returns the problem, or an empty string.
    QString run();
    QString download(const ModelArtifact& artifact, const QString& target);
    QString verify(const ModelArtifact& artifact, const QString& file);

    const QString dataDir_;
    const ModelPlan plan_;
    std::atomic<bool> cancelled_{false};
    std::unique_ptr<QThread> thread_;
};

} // namespace ws::ui
