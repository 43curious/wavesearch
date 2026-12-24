#include "Refinement.hpp"

#include "CoreText.hpp"
#include "Waveform.hpp"

#include <QDateTime>
#include <QDir>
#include <QElapsedTimer>
#include <QFileInfo>

#ifdef Q_OS_WIN
#include <qt_windows.h>
#endif

namespace ws::ui {
namespace {

qint64 monotonicMs()
{
    static const QElapsedTimer timer = [] { QElapsedTimer t; t.start(); return t; }();
    return timer.elapsed();
}

uint32_t powerFlags()
{
#if defined(Q_OS_WIN)
    SYSTEM_POWER_STATUS power;
    if (!GetSystemPowerStatus(&power)) return 0;
    return (power.ACLineStatus == 0 ? WS_REFINEMENT_FLAG_ON_BATTERY : 0u)
        | (power.SystemStatusFlag == 1 ? WS_REFINEMENT_FLAG_LOW_POWER_MODE : 0u);
#elif defined(Q_OS_LINUX)
    // Desktops have no mains supply entry, so only a known offline one counts.
    const QDir supplies(QStringLiteral("/sys/class/power_supply"));
    bool sawMains = false;
    for (const QString &name : supplies.entryList(QDir::Dirs | QDir::NoDotAndDotDot)) {
        QFile type(supplies.filePath(name + QStringLiteral("/type"))), online(supplies.filePath(name + QStringLiteral("/online")));
        if (!type.open(QIODevice::ReadOnly) || type.readAll().trimmed() != "Mains" || !online.open(QIODevice::ReadOnly)) continue;
        if (online.readAll().trimmed() == "1") return 0;
        sawMains = true;
    }
    return sawMains ? WS_REFINEMENT_FLAG_ON_BATTERY : 0u;
#else
    return 0;
#endif
}

double systemIdleSeconds(qint64 lastActivityMs)
{
#ifdef Q_OS_WIN
    LASTINPUTINFO input{sizeof(LASTINPUTINFO), 0};
    if (GetLastInputInfo(&input)) return double(GetTickCount() - input.dwTime) / 1000.0;
#endif
    // Linux has no session-idle query common to X11 and Wayland, so idle there
    // means "WaveSearch itself has not been used".
    return double(monotonicMs() - lastActivityMs) / 1000.0;
}

} // namespace

ClapPaths ClapPaths::find(const QString &dataDir)
{
    ClapPaths paths{qEnvironmentVariable("WS_ORT_LIBRARY"), qEnvironmentVariable("WS_CLAP_MODEL_DIR")};
    const QDir bundle(dataDir + QStringLiteral("/wavesearch-clap"));
    if (paths.model.isEmpty() && bundle.exists(QStringLiteral("model/manifest.json"))) paths.model = bundle.filePath(QStringLiteral("model"));
    if (paths.runtime.isEmpty()) {
#ifdef Q_OS_WIN
        const QStringList candidates{QStringLiteral("lib/onnxruntime.dll")};
#else
        const QStringList candidates{QStringLiteral("lib/libonnxruntime.so"), QStringLiteral("lib/libonnxruntime.dylib")};
#endif
        for (const QString &runtime : bundle.entryList({QStringLiteral("onnxruntime-*")}, QDir::Dirs))
            for (const QString &library : candidates)
                if (bundle.exists(runtime + u'/' + library)) paths.runtime = bundle.filePath(runtime + u'/' + library);
    }
    return paths;
}

Refinement::Refinement(ClapPaths clap, QObject *parent) : QThread(parent), clap_(std::move(clap))
{
    qRegisterMetaType<AnalysisStatus>();
    setStackSize(8 * 1024 * 1024);
    noteActivity();
}

Refinement::~Refinement() { stop(); }

void Refinement::noteActivity()
{
    // Wheel and key events arrive in bursts; the policy only counts seconds.
    const qint64 now = monotonicMs();
    if (now - lastActivityMs_.exchange(now) < 250) return;
    if (mode_ == WS_REFINEMENT_MODE_BALANCED) applyPolicy();
}

void Refinement::setMode(uint32_t mode)
{
    mode_ = mode;
    applyPolicy();
}

void Refinement::setFlag(uint32_t flag, bool on)
{
    if (on) flags_ |= flag;
    else flags_ &= ~flag;
    applyPolicy();
}

void Refinement::setFolders(const QList<int> &available)
{
    {
        const QMutexLocker lock(&mutex_);
        folders_ = available;
    }
    setFlag(WS_REFINEMENT_FLAG_HAS_AVAILABLE_LIBRARY, !available.isEmpty());
}

void Refinement::applyPolicy()
{
    if (blocker() == WS_REFINEMENT_BLOCKER_NONE) {
        wake_.wakeAll();
        return;
    }
    // The worker clears interrupted_ before it rechecks the policy, so a step
    // either sees the new state or is cancelled by the generation change.
    interrupted_ = true;
    ws_cancel_refinement();
}

void Refinement::stop()
{
    stopping_ = true;
    interrupted_ = true;
    ws_cancel_refinement();
    wake_.wakeAll();
    wait();
}

void Refinement::restart()
{
    stopping_ = false;
    providerAttempted_ = false;
    start(QThread::LowPriority);
}

void Refinement::setClap(ClapPaths clap)
{
    clap_ = std::move(clap);
    semanticError_.clear();
}

uint32_t Refinement::blocker() const
{
    WSRefinementPolicyInput input{};
    input.struct_size = sizeof(input);
    input.version = WS_REFINEMENT_POLICY_VERSION;
    input.mode = mode_;
    input.flags = flags_ | powerFlags();
    input.idle_seconds = systemIdleSeconds(lastActivityMs_);
    WSRefinementPolicyDecision decision{};
    decision.struct_size = sizeof(decision);
    decision.version = WS_REFINEMENT_POLICY_VERSION;
    return ws_refinement_policy_evaluate_v1(&input, &decision) == 0 ? decision.blocker : WS_REFINEMENT_BLOCKER_USER_PAUSED;
}

void Refinement::pause(int milliseconds)
{
    QMutexLocker lock(&mutex_);
    if (!stopping_) wake_.wait(&mutex_, milliseconds);
}

void Refinement::run()
{
    schedule_ = ws_refinement_schedule_create_v1();
    // Compressed files wait for this host's decoder instead of failing.
    ws_host_audio_set_enabled(1);
    while (!stopping_) {
        interrupted_ = false;
        const uint64_t generation = ws_refinement_generation();
        AnalysisStatus status;
        status.blocker = blocker();
        status.semanticError = semanticError_;
        status.counts.struct_size = sizeof(status.counts);
        const bool readable = ws_refinement_status_v1(&status.counts) == 0;
        if (status.blocker != WS_REFINEMENT_BLOCKER_NONE || !readable) {
            emit statusChanged(status);
            pause(status.blocker == WS_REFINEMENT_BLOCKER_WAITING_FOR_IDLE ? 400 : 2000);
            continue;
        }
        const WSRefinementStatus &counts = status.counts;
        const bool canLoad = clap_.available() && !providerAttempted_;
        uint32_t ready = 0;
        if (counts.waveform_pending > 0 || counts.waveform_work_pending) ready |= WS_REFINEMENT_QUEUE_WAVEFORM;
        if (counts.acoustic_pending > 0) ready |= WS_REFINEMENT_QUEUE_ACOUSTIC;
        if (counts.semantic_available ? counts.semantic_pending > 0 : canLoad) ready |= WS_REFINEMENT_QUEUE_SEMANTIC;
        const uint32_t queue = ws_refinement_schedule_next_v1(schedule_, ready, monotonicMs());
        status.activeQueue = queue;
        emit statusChanged(status);
        if (queue == 0) {
            pause(2000);
            continue;
        }
        if (queue == WS_REFINEMENT_QUEUE_WAVEFORM) waveformStep();
        else if (queue == WS_REFINEMENT_QUEUE_SEMANTIC && !counts.semantic_available) loadProvider();
        else pendingStep(queue, generation);
    }
    ws_clap_unload();
    ws_refinement_schedule_destroy_v1(schedule_);
    schedule_ = nullptr;
}

bool Refinement::waveformStep()
{
    WSWaveformWorkClaim claim{};
    claim.struct_size = sizeof(claim);
    if (ws_waveform_work_claim_v2(&claim) != 1) {
        ws_refinement_schedule_defer_v1(schedule_, WS_REFINEMENT_QUEUE_WAVEFORM, monotonicMs() + 1000);
        return false;
    }
    QString path = catalogPath(claim.file_id);
    if (path.isEmpty()) path = QString::fromUtf8(claim.path);
    if (!QFileInfo::exists(path)) {
        // Probably an offline drive: keep the work and look again later.
        ws_waveform_work_release(claim.file_id, claim.claim_token);
        if (++missingWaveforms_ >= 8) {
            missingWaveforms_ = 0;
            ws_refinement_schedule_defer_v1(schedule_, WS_REFINEMENT_QUEUE_WAVEFORM, monotonicMs() + 30'000);
        }
        return false;
    }
    missingWaveforms_ = 0;
    qint64 renewed = monotonicMs();
    const auto outcome = analyzeWaveform(claim.file_id, path, false, [&] {
        if (monotonicMs() - renewed > 60'000) {
            renewed = monotonicMs();
            if (ws_waveform_work_renew(claim.file_id, claim.claim_token) != 0) return true;
        }
        return interrupted_.load();
    });
    if (outcome.status == DecodeStatus::Failed && QFileInfo::exists(path)) {
        const QByteArray detail = outcome.error.toUtf8();
        if (ws_waveform_work_fail_v2(claim.file_id, claim.content_hash, claim.file_size, claim.mtime_ns, claim.claim_token, 1, detail.constData()) == 0)
            return true;
    }
    ws_waveform_work_release(claim.file_id, claim.claim_token);
    // An unrecorded failure stays pending, so do not claim it again at once.
    if (outcome.status == DecodeStatus::Failed)
        ws_refinement_schedule_defer_v1(schedule_, WS_REFINEMENT_QUEUE_WAVEFORM, monotonicMs() + 30'000);
    return outcome.status == DecodeStatus::Ok;
}

int Refinement::nextFolder(uint32_t queue)
{
    const QMutexLocker lock(&mutex_);
    if (folders_.isEmpty()) return -1;
    const qsizetype last = folders_.indexOf(lastFolder_.value(queue, -1));
    return lastFolder_[queue] = folders_[(last + 1) % folders_.size()];
}

bool Refinement::pendingStep(uint32_t queue, uint64_t generation)
{
    const int folder = nextFolder(queue);
    if (folder < 0) return false;
    const bool acoustic = queue == WS_REFINEMENT_QUEUE_ACOUSTIC;
    const int completed = acoustic ? ws_acoustic_index_pending_v2(folder, WS_REFINEMENT_STEP_FILES, generation)
                                   : ws_clap_index_pending_v2(folder, WS_REFINEMENT_STEP_FILES, generation);
    bool progressed = completed > 0;
    if (completed == 0) progressed = hostAudioStep(folder, generation) == HostStep::Resolved;
    if (interrupted_) return false;
    if (progressed) {
        idleFolders_[queue] = 0;
        return true;
    }
    int available;
    {
        const QMutexLocker lock(&mutex_);
        available = int(folders_.size());
    }
    if (completed < 0 || ++idleFolders_[queue] >= available) {
        idleFolders_[queue] = 0;
        // An offline library must not keep the finished groups hidden.
        if (acoustic && completed == 0) ws_acoustic_flush_groups_v1();
        ws_refinement_schedule_defer_v1(schedule_, queue, monotonicMs() + (completed < 0 ? 2000 : 30'000));
    }
    return false;
}

Refinement::HostStep Refinement::hostAudioStep(int folder, uint64_t generation)
{
    WSHostAudioItem item{};
    QString path;
    // Skip a few missing files, which may only be offline.
    for (int after = 0, skipped = 0;; after = item.file_id) {
        item = {};
        item.struct_size = sizeof(item);
        const int found = ws_host_audio_next(folder, after, &item);
        if (found < 0) return HostStep::Failed;
        if (found == 0) return after == 0 ? HostStep::Idle : HostStep::Deferred;
        path = catalogPath(item.file_id);
        if (path.isEmpty()) path = QString::fromUtf8(item.path);
        if (QFileInfo::exists(path)) break;
        if (++skipped == 8) return HostStep::Deferred;
    }
    auto fail = [&](const QString &detail) {
        return ws_host_audio_fail(item.file_id, item.content_hash, item.needs, detail.toUtf8().constData()) == 0 ? HostStep::Resolved : HostStep::Failed;
    };

    const PcmCancelled cancelled = [&] { return interrupted_.load(); };
    PcmClip clip;
    DecodeResult decoded = clip.open(path, cancelled);
    if (decoded.status == DecodeStatus::Cancelled) return HostStep::Deferred;
    if (decoded.status == DecodeStatus::Failed) return QFileInfo::exists(path) ? fail(decoded.error) : HostStep::Deferred;
    WSHostAudioSession *session = ws_host_audio_begin(item.file_id, item.content_hash, item.needs, clip.info().frames,
                                                      uint32_t(clip.info().channels), uint32_t(clip.info().sampleRate));
    if (!session) return lastError() == u"InvalidPcmContract" ? fail(QStringLiteral("InvalidPcmContract")) : HostStep::Failed;
    QString coreError;
    decoded = clip.replay([&](const float *samples, qint64 frames, const PcmInfo &) {
        if (ws_host_audio_push(session, samples, frames) == 0) return true;
        coreError = lastError();
        return false;
    }, cancelled);
    if (decoded.status != DecodeStatus::Ok) {
        ws_host_audio_cancel(session);
        if (interrupted_) return HostStep::Deferred;
        // These describe the audio itself, so retrying cannot help.
        if (coreError == u"NonFiniteSample" || coreError == u"InvalidPcmContract") return fail(coreError);
        return HostStep::Failed;
    }
    const int published = ws_host_audio_finish(session, generation);
    if (published == -2) return fail(QStringLiteral("InconsistentLength"));
    return published >= 0 ? HostStep::Resolved : HostStep::Failed;
}

bool Refinement::loadProvider()
{
    providerAttempted_ = true;
    const int loaded = ws_clap_load(nativePath(clap_.runtime).constData(), nativePath(clap_.model).constData(), 2);
    semanticError_ = loaded == 0 ? QString() : lastError();
    return loaded == 0;
}

} // namespace ws::ui
