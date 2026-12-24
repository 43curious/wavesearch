// Background waveform, fingerprint and semantic work. Admission, fairness and
// backoff come from the core; this thread reports host facts and decodes audio.
#pragma once
#include "wavesearch.h"

#include <QHash>
#include <QMutex>
#include <QStringList>
#include <QThread>
#include <QVector>
#include <QWaitCondition>
#include <atomic>

namespace ws::ui {

struct AnalysisStatus {
    WSRefinementStatus counts{};
    uint32_t blocker = WS_REFINEMENT_BLOCKER_NONE;
    uint32_t activeQueue = 0;
    QString semanticError;
};

struct ClapPaths {
    QString runtime;
    QString model;
    bool available() const { return !runtime.isEmpty() && !model.isEmpty(); }
    // WS_ORT_LIBRARY and WS_CLAP_MODEL_DIR, or an installation under dataDir.
    static ClapPaths find(const QString &dataDir);
};

class Refinement : public QThread {
    Q_OBJECT
public:
    explicit Refinement(ClapPaths clap, QObject *parent = nullptr);
    ~Refinement() override;

    // Main-thread inputs. Any change that now blocks work interrupts the current step.
    void setMode(uint32_t mode);
    void setFlag(uint32_t flag, bool on);
    void setFolders(const QList<int> &available);
    void noteActivity();
    void stop(); // cancels and joins
    void restart(); // after stop, once the catalog is open again
    void setClap(ClapPaths clap); // while stopped
    bool hasClap() const { return clap_.available(); }

signals:
    void statusChanged(const ws::ui::AnalysisStatus &status);

protected:
    void run() override;

private:
    uint32_t blocker() const;
    void applyPolicy();
    void pause(int milliseconds);
    bool waveformStep();
    bool pendingStep(uint32_t queue, uint64_t generation);
    enum class HostStep { Idle, Resolved, Deferred, Failed };
    HostStep hostAudioStep(int folder, uint64_t generation);
    bool loadProvider();
    int nextFolder(uint32_t queue);

    ClapPaths clap_;
    std::atomic<uint32_t> mode_{WS_REFINEMENT_MODE_BALANCED};
    std::atomic<uint32_t> flags_{0};
    std::atomic<qint64> lastActivityMs_{0};
    std::atomic<bool> stopping_{false};
    std::atomic<bool> interrupted_{false};
    QMutex mutex_;
    QWaitCondition wake_;
    QVector<int> folders_; // guarded by mutex_
    // Worker-thread state.
    WSRefinementSchedule *schedule_ = nullptr;
    QHash<uint32_t, int> lastFolder_;
    QHash<uint32_t, int> idleFolders_;
    int missingWaveforms_ = 0;
    bool providerAttempted_ = false;
    QString semanticError_;
};

} // namespace ws::ui

Q_DECLARE_METATYPE(ws::ui::AnalysisStatus)
