#pragma once

#include "DirectoryWatcher.hpp"

#include <QList>
#include <QMap>
#include <QObject>
#include <QSet>
#include <QString>
#include <QStringList>
#include <QTimer>
#include <map>
#include <memory>

namespace ws::ui {

struct LibraryEntry {
    int id = 0;
    QString name;
    QString path;
    QString volume; // Mount point when added; empty for older settings.
    int fileCount = 0;
    bool sharesTags = false; // Through the folder itself.
};

/// Whether one folder is, or contains, the other.
bool foldersOverlap(const QString& a, const QString& b);

/// Watches libraries recursively and notices drives that come and go. Changes
/// are only hints: rescanNeeded names what the core should reconcile.
class LibraryMonitor final : public QObject {
    Q_OBJECT

public:
    explicit LibraryMonitor(QObject* parent = nullptr);

    void setLibraries(const QList<LibraryEntry>& libraries);
    /// Requests are held back while a scan runs, and merged.
    void setScanning(bool scanning);
    void requestFullScan(int id);
    void stop();

    bool isAvailable(int id) const { return available_.contains(id); }
    QList<int> available() const { return available_.values(); }

signals:
    /// No directories means the complete library.
    void rescanNeeded(int id, const QStringList& directories);
    void availabilityChanged();
    void watchFailed(const QString& message);

private:
    struct Pending {
        bool full = false;
        QSet<QString> directories;
    };
    void refreshAvailability();
    void enqueue(int id, const QString& directory);
    void flush();

    QMap<int, LibraryEntry> libraries_;
    QSet<int> available_;
    QMap<int, Pending> pending_;
    std::map<int, std::unique_ptr<DirectoryWatcher>> watchers_;
    QTimer settle_;
    QTimer availability_;
    bool scanning_ = false;
};

} // namespace ws::ui
