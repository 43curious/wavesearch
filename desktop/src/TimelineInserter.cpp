#include "TimelineInserter.hpp"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QStandardPaths>
#include <QTimer>

namespace ws::ui {

QList<TimelineEditor> TimelineEditor::installed() {
#if defined(Q_OS_WIN)
    const QString programs = qEnvironmentVariable("ProgramFiles", QStringLiteral("C:/Program Files"));
    const QStringList resolve{programs + QStringLiteral("/Blackmagic Design/DaVinci Resolve/fuscript.exe")};
    const QStringList reaper{programs + QStringLiteral("/REAPER (x64)/reaper.exe"), programs + QStringLiteral("/REAPER/reaper.exe")};
#elif defined(Q_OS_MACOS)
    const QStringList resolve{QStringLiteral("/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript")};
    const QStringList reaper{QStringLiteral("/Applications/REAPER.app/Contents/MacOS/REAPER")};
#else
    const QStringList resolve{QStringLiteral("/opt/resolve/libs/Fusion/fuscript")};
    const QStringList reaper{QStandardPaths::findExecutable(QStringLiteral("reaper")), QStringLiteral("/opt/REAPER/reaper"),
                             QDir::homePath() + QStringLiteral("/opt/REAPER/reaper")};
#endif
    QList<TimelineEditor> found;
    const auto add = [&found](uint32_t id, const QString& name, const QStringList& paths) {
        for (const auto& path : paths) {
            if (path.isEmpty() || !QFileInfo(path).isExecutable()) continue;
            found.append({id, name, path});
            return;
        }
    };
    add(WS_EDITOR_RESOLVE, QStringLiteral("DaVinci Resolve"), resolve);
    add(WS_EDITOR_REAPER, QStringLiteral("REAPER"), reaper);
    return found;
}

TimelineInserter::~TimelineInserter() {
    if (!process_) return;
    process_->disconnect(this);
    process_->kill();
    process_->waitForFinished(2'000);
}

void TimelineInserter::insert(const TimelineEditor& editor, const std::vector<TimelineClip>& clips) {
    if (process_) {
        emit finished(tr("The previous sound is still being inserted"), true);
        return;
    }
    std::string error;
    const auto script = Engine::timelineScript(editor.id, clips, &error);
    if (!scripts_) scripts_ = std::make_unique<QTemporaryDir>();
    const QString path = scripts_->filePath(QStringLiteral("insert-%1.lua").arg(editor.id));
    QFile file(path);
    if (!script || !scripts_->isValid() || !file.open(QIODevice::WriteOnly) ||
        file.write(script->data(), static_cast<qint64>(script->size())) != static_cast<qint64>(script->size())) {
        emit finished(tr("Could not prepare the insertion: %1").arg(script ? file.errorString() : QString::fromStdString(error)), true);
        return;
    }
    file.close();
    if (editor.id == WS_EDITOR_REAPER) {
        const bool started = QProcess::startDetached(editor.program, {QStringLiteral("-nonewinst"), path});
        emit finished(started ? tr("Sent to %1").arg(editor.name) : tr("Could not open %1").arg(editor.name), !started);
        return;
    }
    process_ = new QProcess(this);
    const auto done = [this, name = editor.name] {
        if (!process_) return;
        const QString output = QString::fromUtf8(process_->readAllStandardOutput());
        process_->deleteLater();
        process_ = nullptr;
        report(output, name);
    };
    connect(process_, &QProcess::finished, this, done);
    connect(process_, &QProcess::errorOccurred, this, [done](QProcess::ProcessError problem) {
        if (problem == QProcess::FailedToStart) done(); // Any other problem also finishes.
    });
    QTimer::singleShot(30'000, process_, &QProcess::kill);
    process_->start(editor.program, {QStringLiteral("-q"), path});
}

void TimelineInserter::report(const QString& output, const QString& editorName) {
    const auto says = [&output](const char* status) { return output.contains(QStringLiteral("WAVESEARCH ") + QLatin1String(status)); };
    if (says("ok")) emit finished(tr("Inserted at the playhead in %1").arg(editorName), false);
    else if (says("not-connected"))
        emit finished(tr("Open DaVinci Resolve Studio and set External scripting to Local in Preferences > System > General"), true);
    else if (says("import-failed")) emit finished(tr("%1 could not import this sound").arg(editorName), true);
    else if (says("track-failed") || says("insert-failed")) emit finished(tr("%1 could not insert the sound").arg(editorName), true);
    else emit finished(tr("Open a timeline in %1 first").arg(editorName), true); // Its interpreter can stop without a message.
}

} // namespace ws::ui
