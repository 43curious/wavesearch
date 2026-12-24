#pragma once

#include "CoreBridge.hpp"

#include <QList>
#include <QObject>
#include <QProcess>
#include <QString>
#include <QTemporaryDir>
#include <memory>

namespace ws::ui {

struct TimelineEditor {
    uint32_t id; // WS_EDITOR_*
    QString name;
    QString program;

    static QList<TimelineEditor> installed();
};

/// Places sounds at the playhead of a running editor through its own scripting.
class TimelineInserter final : public QObject {
    Q_OBJECT

public:
    using QObject::QObject;
    ~TimelineInserter() override;

    /// One insertion runs at a time; `finished` always follows.
    void insert(const TimelineEditor& editor, const std::vector<TimelineClip>& clips);

signals:
    void finished(const QString& message, bool failed);

private:
    void report(const QString& output, const QString& editorName);

    std::unique_ptr<QTemporaryDir> scripts_;
    QProcess* process_ = nullptr;
};

} // namespace ws::ui
