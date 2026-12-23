#pragma once

#include "CoreBridge.hpp"

#include <QMutex>
#include <QObject>
#include <QString>
#include <memory>
#include <vector>

namespace ws::ui {

/// Owns the libwavesearch Engine on a dedicated worker QThread so blocking
/// SQLite, scan, waveform, and host-decoded refinement calls never stall Qt UI.
class LibraryWorker final : public QObject {
    Q_OBJECT

public:
    explicit LibraryWorker(QObject* parent = nullptr);
    ~LibraryWorker() override;

    /// Thread-safe: cancels any currently running search query immediately.
    void cancelActiveQuery();

public slots:
    void openCatalog(const QString& dbPath);
    void closeCatalog();
    void indexFolder(int folderId, const QString& rootPath, bool deep);
    void indexSubtree(int folderId, const QString& rootPath, const QString& relativeDir);
    void removeFolder(int folderId);
    void runSearch(quint64 token, const QString& queryText, int folderId, bool favouritesOnly);
    void runSelectsBrowse(quint64 token, uint32_t kind, const QString& name, int folderId);
    void runExampleSearch(quint64 token, int fileId, const QString& path, int folderId);
    void loadCategories(int folderId);
    void loadWaveform(quint64 token, int fileId, const QString& path);
    void toggleFavourite(int fileId, bool enabled);
    void addTag(int fileId, const QString& tag);
    void addCollection(int fileId, const QString& name, qint64 startMs, qint64 endMs);
    void exportSelectsJson(const QString& destination);
    void importSelectsJson(const QString& source);
    void refineNextHostAudio(int folderId);
    void createBackup(const QString& destination);
    void restoreBackup(const QString& source);
    void refreshStatus();

signals:
    void catalogOpened(bool ok, const QString& error);
    void folderIndexed(int folderId, int fileCount, const QString& error);
    void folderRemoved(int folderId, const QString& error);
    void searchFinished(quint64 token, std::vector<ws::SoundFile> files, bool hasMore, const QString& error);
    void categoriesLoaded(std::vector<ws::CategoryFacet> facets);
    void metadataLoaded(int fileId, ws::FileMetadata metadata);
    void waveformLoaded(quint64 token, int fileId, std::vector<float> peaks);
    void operationNotice(const QString& message, bool isError);
    void statusUpdated(ws::RefinementStatus status);

private:
    ws::Engine engine_;
    QMutex queryMutex_;
    std::shared_ptr<ws::QueryHandle> activeQuery_;
};

} // namespace ws::ui
