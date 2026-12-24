#pragma once

#include "CoreBridge.hpp"
#include "Selects.hpp"

#include <QList>
#include <QMutex>
#include <QObject>
#include <QString>
#include <QStringList>
#include <memory>
#include <vector>

namespace ws::ui {

/// What the results list shows, from `offset` on.
struct BrowseRequest {
    enum class Kind { Search, Favourites, Tag, Collection, Similar };
    quint64 token = 0;
    Kind kind = Kind::Search;
    QString text; // The query, or a tag or collection name.
    int folderId = -1;
    int similarTo = 0; // File ID for Similar.
    uint32_t sort = WS_SORT_RELEVANCE; // Not for Similar.
    bool descending = false;
    uint32_t offset = 0;
};

/// Owns the libwavesearch Engine on a dedicated worker QThread so blocking
/// SQLite and scan calls never stall the Qt UI.
class LibraryWorker final : public QObject {
    Q_OBJECT

public:
    explicit LibraryWorker(QObject* parent = nullptr);
    ~LibraryWorker() override;

    /// Thread-safe: cancels any currently running search query immediately.
    void cancelActiveQuery();

    // Everything below blocks and runs on the worker thread.
    void openCatalog(const QString& dbPath);
    void closeCatalog();
    /// No directories means the complete library.
    void indexFolder(int folderId, const QString& rootPath, const QStringList& directories, bool deep);
    void removeFolder(int folderId);
    void browse(const BrowseRequest& request);
    void loadCategories(int folderId);
    void loadSelects();
    void setFavourite(const std::vector<int>& fileIds, bool enabled);
    void editTag(const std::vector<int>& fileIds, const QString& tag, bool enabled);
    void editCollection(const std::vector<int>& fileIds, const SavedCollection& collection, bool enabled);
    void renameSelects(uint32_t kind, const QString& from, const QString& to);
    void syncSharedTags(int folderId, const QString& path);
    void readMetadata(const QString& path);
    void editMetadata(const std::vector<int>& fileIds, const QByteArray& json, bool renameToUcs);
    void exportSelectsJson(const QString& destination);
    void importSelectsJson(const QString& source);
    void createBackup(const QString& destination);
    void restoreBackup(const QString& source);

signals:
    void catalogOpened(bool ok, const QString& error);
    void folderIndexed(int folderId, int fileCount, const QString& error, ws::ScanIssues skipped);
    void folderRemoved(int folderId, const QString& error);
    void browseFinished(quint64 token, ws::SearchPage page);
    void categoriesLoaded(std::vector<ws::CategoryFacet> facets);
    void metadataLoaded(int fileId, ws::FileMetadata metadata);
    void selectsLoaded(ws::ui::Selects selects);
    void backupRestored(bool ok);
    void selectsEdited();
    void sharedTagsSynced(int folderId, bool received, const QString& error);
    void metadataRead(const QByteArray& json, const QString& error);
    /// `error` is the first failure's.
    void metadataEdited(int changed, int total, const QString& error);
    void operationNotice(const QString& message, bool isError);

private:
    ws::SearchPage page(ws::QueryHandle& query, const BrowseRequest& request);
    void finishEdit(bool ok, const std::string& error, const QString& notice = {});

    ws::Engine engine_;
    QMutex queryMutex_;
    std::shared_ptr<ws::QueryHandle> activeQuery_;
};

} // namespace ws::ui
