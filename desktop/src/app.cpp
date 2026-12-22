#include "app.h"

#include "clips.h"

#include <QClipboard>
#include <QCoreApplication>
#include <QDesktopServices>
#include <QDir>
#include <QDrag>
#include <QEvent>
#include <QFile>
#include <QGuiApplication>
#include <QLocale>
#include <QMimeData>
#include <QProcess>
#include <QSaveFile>

App::App(const QString &dataDir)
    : dataDir_(dataDir), settings_(dataDir + QStringLiteral("/settings.ini"), QSettings::IniFormat),
      library_(catalogWorker_, settings_), refinement_(ClapPaths::find(dataDir))
{
    player_.setVolume(settings_.value(QStringLiteral("volume"), 1.0).toDouble());
    refinement_.setMode(uint32_t(refinementMode()));

    connect(&library_, &Library::foldersChanged, this, [this] {
        results_.setFolders(library_.ids());
        refinement_.setFolders(library_.available());
    });
    connect(&library_, &Library::scanningChanged, this, [this] { refinement_.setFlag(WS_REFINEMENT_FLAG_METADATA_SCANNING, library_.scanning()); });
    connect(&library_, &Library::catalogChanged, &results_, &Results::refresh);
    connect(&library_, &Library::failed, this, &App::notice);
    connect(&results_, &Results::failed, this, &App::notice);
    connect(&results_, &Results::searchingChanged, this, [this] { refinement_.setFlag(WS_REFINEMENT_FLAG_SEARCHING, results_.searching()); });
    connect(&player_, &Player::playingChanged, this, [this] { refinement_.setFlag(WS_REFINEMENT_FLAG_PLAYING, player_.playing()); });
    connect(&player_, &Player::waveformChanged, this, [this] { refinement_.setFlag(WS_REFINEMENT_FLAG_SELECTED_ANALYSIS, player_.analyzing()); });
    connect(&player_, &Player::fileChanged, this, &App::cancelExport);
    connect(&player_, &Player::optionsChanged, this, [this] { settings_.setValue(QStringLiteral("volume"), player_.volume()); });
    connect(&refinement_, &Refinement::statusChanged, this, [this](const RefinementStatus &status) {
        status_ = status;
        emit refinementChanged();
    });
    qApp->installEventFilter(this);
}

App::~App()
{
    // Stop admission, cancel, join, then close the catalog.
    qApp->removeEventFilter(this);
    cancelExport();
    library_.stop();
    results_.stop();
    player_.clear();
    player_.stopAnalysis();
    refinement_.stop();
    exportWorker_.drain();
    catalogWorker_.drain();
    ws_engine_destroy_v1(engine_);
}

bool App::open(QString *error)
{
    constexpr uint64_t required = WS_CAP_QUERY_CANCELLATION | WS_CAP_WAVEFORM_V1 | WS_CAP_HOST_AUDIO | WS_CAP_SUBTREE_SCAN
        | WS_CAP_REFINEMENT_POLICY | WS_CAP_LONG_PATHS | WS_CAP_ENGINE_HANDLE | WS_CAP_PORTABLE_SELECTS;
    if (ws_abi_version() != WS_ABI_VERSION || (ws_capabilities() & required) != required) {
        *error = tr("The installed search library does not match this version of WaveSearch");
        return false;
    }
    engine_ = ws_engine_create_v1();
    if (!engine_ || ws_engine_open_v1(engine_, core::nativePath(dataDir_ + QStringLiteral("/catalog.sqlite")).constData()) != 0) {
        *error = tr("The catalog could not be opened: %1").arg(core::lastError());
        return false;
    }
    open_ = true;
    library_.start();
    results_.start();
    refinement_.start(QThread::LowPriority);
    return true;
}

QString App::version() const { return QCoreApplication::applicationVersion(); }
QString App::exportsFolder() const { return dataDir_ + QStringLiteral("/Exports"); }

void App::setCopyToExports(bool on)
{
    settings_.setValue(QStringLiteral("copyToExports"), on);
    emit preferencesChanged();
}

void App::setAutoplay(bool on)
{
    settings_.setValue(QStringLiteral("autoplay"), on);
    emit preferencesChanged();
}

void App::setRefinementMode(int mode)
{
    if (mode < int(WS_REFINEMENT_MODE_FAST_ONLY) || mode > int(WS_REFINEMENT_MODE_COMPLETE)) return;
    settings_.setValue(QStringLiteral("refinementMode"), mode);
    refinement_.setMode(uint32_t(mode));
    emit preferencesChanged();
}

QString App::refinementTitle() const
{
    switch (status_.blocker) {
    case WS_REFINEMENT_BLOCKER_FAST_ONLY: return tr("Analysis off");
    case WS_REFINEMENT_BLOCKER_USER_PAUSED: return tr("Analysis paused");
    case WS_REFINEMENT_BLOCKER_METADATA_SCAN: return tr("Scanning libraries");
    case WS_REFINEMENT_BLOCKER_SEARCH:
    case WS_REFINEMENT_BLOCKER_PLAYBACK:
    case WS_REFINEMENT_BLOCKER_SELECTED_ANALYSIS:
    case WS_REFINEMENT_BLOCKER_WAITING_FOR_IDLE: return tr("Analysis waits until idle");
    case WS_REFINEMENT_BLOCKER_LOW_POWER_MODE:
    case WS_REFINEMENT_BLOCKER_BATTERY_POWER: return tr("Analysis waits for mains power");
    case WS_REFINEMENT_BLOCKER_NO_LIBRARIES: return tr("No library available");
    default: return status_.activeQueue ? tr("Analyzing sounds") : tr("Up to date");
    }
}

QString App::refinementDetail() const
{
    const QLocale locale;
    auto line = [&](const QString &name, int64_t ready, int64_t pending) {
        return tr("%1: %2 of %3").arg(name, locale.toString(qlonglong(ready)), locale.toString(qlonglong(ready + pending)));
    };
    const WSRefinementStatus &counts = status_.counts;
    QStringList lines{line(tr("Waveforms"), counts.waveform_ready, counts.waveform_pending),
                      line(tr("Similar sounds"), counts.acoustic_ready, counts.acoustic_pending)};
    if (counts.semantic_available) lines << line(tr("Semantic search"), counts.semantic_ready, counts.semantic_pending);
    if (!status_.semanticError.isEmpty()) lines << tr("Semantic search could not load: %1").arg(status_.semanticError);
    return lines.join(u'\n');
}

bool App::eventFilter(QObject *watched, QEvent *event)
{
    switch (event->type()) {
    case QEvent::KeyPress:
    case QEvent::MouseButtonPress:
    case QEvent::Wheel: refinement_.noteActivity(); break;
    default: break;
    }
    return QObject::eventFilter(watched, event);
}

void App::select(int row)
{
    if (const SoundFile *file = results_.file(row)) player_.select(*file, autoplay());
}

void App::cancelExport()
{
    if (!exportCancelled_) return;
    *exportCancelled_ = true;
    exportCancelled_.reset();
    emit exportingChanged();
}

void App::prepareForEditor(const SoundFile &file, bool useRange, std::function<void(const QString &)> ready)
{
    if (file.id == 0) return;
    // Keeping files in place passes the complete original, even for a range.
    if (!copyToExports()) return ready(file.path);
    cancelExport();
    exportCancelled_ = std::make_shared<std::atomic<bool>>(false);
    emit exportingChanged();
    const bool ranged = useRange && player_.hasRange();
    exportWorker_.post([this, file, start = ranged ? player_.rangeStart() : 0.0, end = ranged ? player_.rangeEnd() : 1.0,
                        directory = exportsFolder(), cancelled = exportCancelled_, ready = std::move(ready)] {
        if (*cancelled) return;
        const clips::Export result = clips::create(file, start, end, directory, [&] { return cancelled->load(); });
        QMetaObject::invokeMethod(this, [this, result, cancelled, ready] {
            if (*cancelled) return;
            exportCancelled_.reset();
            emit exportingChanged();
            if (result.path.isEmpty()) emit notice(tr("Could not prepare the audio: %1").arg(result.error));
            else ready(result.path);
        });
    });
}

void App::startDrag(const QString &path)
{
    // A copy can finish after the button is released; the drag is over by then.
    if (!(QGuiApplication::mouseButtons() & Qt::LeftButton)) {
        if (copyToExports()) emit notice(tr("The copy is ready in Exports. Drag again or use Copy for Editor."));
        return;
    }
    auto *drag = new QDrag(this);
    auto *data = new QMimeData;
    data->setUrls({QUrl::fromLocalFile(path)});
    drag->setMimeData(data);
    drag->exec(Qt::CopyAction);
}

void App::beginDrag(int row)
{
    const SoundFile *file = results_.file(row);
    if (!file) return;
    prepareForEditor(*file, false, [this](const QString &path) {
        QTimer::singleShot(0, this, [this, path] { startDrag(path); }); // Leave the pointer handler first.
    });
}

void App::beginRangeDrag()
{
    prepareForEditor(player_.file(), true, [this](const QString &path) { QTimer::singleShot(0, this, [this, path] { startDrag(path); }); });
}

void App::copyForEditor()
{
    prepareForEditor(player_.file(), true, [this](const QString &path) {
        auto *data = new QMimeData;
        data->setUrls({QUrl::fromLocalFile(path)});
        QGuiApplication::clipboard()->setMimeData(data);
        emit notice(copyToExports() ? tr("Exported audio copied for editor") : tr("Original file copied for editor"));
    });
}

void App::reveal()
{
    const QString path = player_.file().path;
    if (path.isEmpty()) return;
#ifdef Q_OS_WIN
    QProcess explorer;
    explorer.setProgram(QStringLiteral("explorer.exe"));
    // Explorer parses its own command line; a quoted path keeps commas and spaces.
    explorer.setNativeArguments(QStringLiteral("/select,\"%1\"").arg(QDir::toNativeSeparators(path)));
    explorer.startDetached();
#else
    QDesktopServices::openUrl(QUrl::fromLocalFile(QFileInfo(path).path()));
#endif
}

void App::openExports()
{
    QDir().mkpath(exportsFolder());
    QDesktopServices::openUrl(QUrl::fromLocalFile(exportsFolder()));
}

void App::catalogTask(std::function<QString()> work)
{
    catalogWorker_.post([this, work = std::move(work)] {
        const QString message = work();
        QMetaObject::invokeMethod(this, [this, message] { emit notice(message); });
    });
}

void App::backUp(const QUrl &destination)
{
    catalogTask([path = core::nativePath(destination.toLocalFile())] {
        return ws_backup_create(path.constData()) == 0 ? tr("Catalog backup saved") : tr("The backup failed: %1").arg(core::lastError());
    });
}

void App::exportSelects(const QUrl &destination)
{
    catalogTask([path = destination.toLocalFile()] {
        char *json = ws_selects_export_v1();
        if (!json) return tr("The export failed: %1").arg(core::lastError());
        const QByteArray bytes(json);
        ws_selects_json_free_v1(json);
        QSaveFile file(path);
        if (!file.open(QIODevice::WriteOnly) || file.write(bytes) != bytes.size() || !file.commit())
            return tr("The export failed: %1").arg(file.errorString());
        return tr("Tags, collections and favourites exported");
    });
}

void App::importSelects(const QUrl &source)
{
    catalogTask([this, path = source.toLocalFile()] {
        QFile file(path);
        if (!file.open(QIODevice::ReadOnly) || file.size() > 16 * 1024 * 1024) return tr("This file cannot be imported");
        const QByteArray bytes = file.readAll();
        WSSelectsImportReport report{};
        report.struct_size = sizeof(report);
        if (ws_selects_import_v1(bytes.constData(), uint64_t(bytes.size()), &report) != 0) return tr("The import failed: %1").arg(core::lastError());
        QMetaObject::invokeMethod(this, [this] { results_.start(); });
        return tr("Imported %1 references; %2 have no matching file yet").arg(report.imported + report.merged).arg(report.unresolved);
    });
}
