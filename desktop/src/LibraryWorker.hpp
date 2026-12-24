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

/// What the results list shows. A continuation starts after the last row reached.
struct BrowseRequest {
    enum class Kind { Search, Favourites, Tag, Collection, Similar };
    quint64 token = 0;
    Kind kind = Kind::Search;
    QString text; // The query, or a tag or collection name.
    int folderId = -1;
    QList<int> folders; // Without a query: the libraries still to list, in order.
    int similarTo = 0; // File ID for Similar.
    QString afterName;
    int afterId = 0;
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
    void setFavourite(int fileId, bool enabled);
    void editTag(int fileId, const QString& tag, bool enabled);
    void editCollection(int fileId, const SavedCollection& collection, bool enabled);
    void renameSelects(uint32_t kind, const QString& from, const QString& to);
    void exportSelectsJson(const QString& destination);
    void importSelectsJson(const QString& source);
    void createBackup(const QString& destination);
    void restoreBackup(const QString& source);

signals:
    void catalogOpened(bool ok, const QString& error);
    void folderIndexed(int folderId, int fileCount, const QString& error, ws::ScanIssues skipped);
    void folderRemoved(int folderId, const QString& error);
    /// `next` continues the list when `hasMore`.
    void browseFinished(quint64 token, std::vector<ws::SoundFile> files, bool hasMore, ws::ui::BrowseRequest next, const QString& error);
    void categoriesLoaded(std::vector<ws::CategoryFacet> facets);
    void metadataLoaded(int fileId, ws::FileMetadata metadata);
    void selectsLoaded(ws::ui::Selects selects);
    void backupRestored(bool ok);
    void operationNotice(const QString& message, bool isError);

private:
    /// Advances `request` past the returned page.
    ws::SearchPage page(ws::QueryHandle& query, BrowseRequest& request);
    ws::SearchPage listLibraries(ws::QueryHandle& query, BrowseRequest& request);
    void finishEdit(bool ok, const std::string& error, const QString& notice = {});

    ws::Engine engine_;
    QMutex queryMutex_;
    std::shared_ptr<ws::QueryHandle> activeQuery_;
};

} // namespace ws::ui
