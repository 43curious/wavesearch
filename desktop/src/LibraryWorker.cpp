#include "LibraryWorker.hpp"

#include "CoreText.hpp"
#include "Storage.hpp"

#include <QFile>
#include <QMutexLocker>
#include <QSaveFile>

namespace ws::ui {

LibraryWorker::LibraryWorker(QObject* parent) : QObject(parent) {}

LibraryWorker::~LibraryWorker() {
    closeCatalog();
}

void LibraryWorker::cancelActiveQuery() {
    QMutexLocker lock(&queryMutex_);
    if (activeQuery_) activeQuery_->cancel();
}

void LibraryWorker::openCatalog(const QString& dbPath) {
    std::string error;
    const bool ok = engine_.open(nativePath(dbPath).toStdString(), &error);
    emit catalogOpened(ok, QString::fromStdString(error));
    if (ok) {
        loadCategories(-1);
        loadSelects();
    }
}

void LibraryWorker::closeCatalog() {
    cancelActiveQuery();
    engine_.close();
}

void LibraryWorker::indexFolder(int folderId, const QString& rootPath, const QStringList& directories, bool deep) {
    std::vector<std::string> relative;
    for (const auto& directory : directories) relative.push_back(directory.toStdString());
    std::string error;
    const std::string root = nativePath(rootPath).toStdString();
    uint32_t flags = deep ? WS_INDEX_DEEP : WS_INDEX_FAST;
    if (ws::servesParallelReads(root)) flags |= WS_INDEX_PARALLEL;
    const bool ok = engine_.indexSubtrees(folderId, root, relative, flags, &error);
    emit folderIndexed(folderId, engine_.folderCount(folderId), ok ? QString() : QString::fromStdString(error), ws::Engine::scanIssues(folderId));
    loadCategories(-1);
    loadSelects(); // Verified moves and removals change which files have annotations.
}

void LibraryWorker::removeFolder(int folderId) {
    std::string error;
    const bool ok = engine_.removeFolder(folderId, &error);
    emit folderRemoved(folderId, ok ? QString() : QString::fromStdString(error));
    loadCategories(-1);
    loadSelects();
}

ws::SearchPage LibraryWorker::listLibraries(ws::QueryHandle& query, BrowseRequest& request) {
    while (!request.folders.isEmpty()) {
        auto found = engine_.listFolderPage(query, request.folders.first(), request.afterName.toStdString(), request.afterId);
        if (found.cancelled || !found.error.empty()) return found;
        if (!found.hasMore) {
            request.folders.removeFirst();
            request.afterName.clear();
            request.afterId = 0;
        } else if (!found.files.empty()) {
            request.afterName = QString::fromStdString(found.files.back().name);
            request.afterId = found.files.back().fileId;
        }
        found.hasMore = !request.folders.isEmpty();
        if (!found.files.empty()) return found;
    }
    return {};
}

ws::SearchPage LibraryWorker::page(ws::QueryHandle& query, BrowseRequest& request) {
    if (request.kind == BrowseRequest::Kind::Search && request.text.trimmed().isEmpty()) return listLibraries(query, request);
    auto found = [&]() -> ws::SearchPage {
        const std::string text = request.text.trimmed().toStdString();
        switch (request.kind) {
        case BrowseRequest::Kind::Favourites:
            return engine_.listFavourites(query, request.folderId, request.afterId);
        case BrowseRequest::Kind::Tag:
            return engine_.listBySelects(query, WS_SELECTS_TAG, text, request.folderId, request.afterId);
        case BrowseRequest::Kind::Collection:
            return engine_.listBySelects(query, WS_SELECTS_COLLECTION, text, request.folderId, request.afterId);
        case BrowseRequest::Kind::Similar: {
            auto similar = engine_.searchByExampleId(query, request.similarTo, request.folderId);
            const auto path = engine_.fullPath(request.similarTo);
            if (similar.notAnalyzed && path && ws::Engine::coreDecodesPath(*path))
                similar = engine_.searchByExamplePath(query, *path, request.folderId);
            if (similar.notAnalyzed) similar.error = tr("This sound has not been analyzed yet. Try again in a moment.").toStdString();
            return similar;
        }
        case BrowseRequest::Kind::Search:
            break;
        }
        return engine_.search(query, text, request.folderId, false);
    }();
    // Ranked results end with their first page.
    if (request.kind == BrowseRequest::Kind::Search || request.kind == BrowseRequest::Kind::Similar) found.hasMore = false;
    else if (!found.files.empty()) request.afterId = found.files.back().fileId;
    return found;
}

void LibraryWorker::browse(const BrowseRequest& request) {
    const auto handle = std::make_shared<ws::QueryHandle>();
    {
        QMutexLocker lock(&queryMutex_);
        activeQuery_ = handle;
    }
    BrowseRequest next = request;
    const ws::SearchPage found = page(*handle, next);
    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_ == handle) activeQuery_.reset();
    }
    if (found.cancelled) return;
    emit browseFinished(request.token, found.files, found.hasMore, next, QString::fromStdString(found.error));
    for (const auto& file : found.files) {
        if (const auto metadata = engine_.fileMetadata(file.fileId)) emit metadataLoaded(file.fileId, *metadata);
    }
}

void LibraryWorker::loadCategories(int folderId) {
    emit categoriesLoaded(engine_.categories(folderId));
}

void LibraryWorker::loadSelects() {
    if (const auto json = engine_.exportSelectsJson()) emit selectsLoaded(Selects::parse(QByteArray::fromStdString(*json)));
}

void LibraryWorker::finishEdit(bool ok, const std::string& error, const QString& notice) {
    if (!ok) emit operationNotice(QString::fromStdString(error), true);
    else if (!notice.isEmpty()) emit operationNotice(notice, false);
    loadSelects(); // Also after a failure, so the interface returns to the saved state.
}

void LibraryWorker::setFavourite(int fileId, bool enabled) {
    std::string error;
    const bool ok = engine_.setFavourite(fileId, enabled, &error);
    finishEdit(ok, error);
}

void LibraryWorker::editTag(int fileId, const QString& tag, bool enabled) {
    std::string error;
    const bool ok = engine_.editTag(fileId, tag.toStdString(), enabled, &error);
    finishEdit(ok, error);
}

void LibraryWorker::editCollection(int fileId, const SavedCollection& collection, bool enabled) {
    std::string error;
    const bool ok = engine_.editCollection(fileId, collection.name.toStdString(), collection.startMs, collection.endMs, enabled, &error);
    finishEdit(ok, error);
}

void LibraryWorker::renameSelects(uint32_t kind, const QString& from, const QString& to) {
    std::string error;
    const bool ok = engine_.renameSelects(kind, from.toStdString(), to.toStdString(), &error);
    finishEdit(ok, error);
}

void LibraryWorker::exportSelectsJson(const QString& destination) {
    std::string error;
    const auto json = engine_.exportSelectsJson(&error);
    if (!json) {
        emit operationNotice(QString::fromStdString(error), true);
        return;
    }
    QSaveFile file(destination);
    if (!file.open(QIODevice::WriteOnly) || file.write(json->data(), static_cast<qint64>(json->size())) != static_cast<qint64>(json->size()) ||
        !file.commit()) {
        emit operationNotice(tr("Could not write %1: %2").arg(destination, file.errorString()), true);
        return;
    }
    emit operationNotice(tr("Exported selects to %1").arg(destination), false);
}

void LibraryWorker::importSelectsJson(const QString& source) {
    constexpr qint64 limit = 16 * 1024 * 1024;
    QFile file(source);
    if (!file.open(QIODevice::ReadOnly)) {
        emit operationNotice(tr("Could not read %1").arg(source), true);
        return;
    }
    const QByteArray data = file.read(limit + 1);
    if (data.size() > limit) {
        emit operationNotice(tr("Selects JSON exceeds 16 MiB limit"), true);
        return;
    }
    std::string error;
    const bool ok = engine_.importSelectsJson(data.toStdString(), &error);
    finishEdit(ok, error, tr("Imported selects from %1").arg(source));
}

void LibraryWorker::createBackup(const QString& destination) {
    std::string error;
    const bool ok = engine_.backupCreate(nativePath(destination).toStdString(), &error);
    emit operationNotice(ok ? tr("Backup saved to %1").arg(destination) : QString::fromStdString(error), !ok);
}

void LibraryWorker::restoreBackup(const QString& source) {
    std::string error;
    const bool ok = engine_.backupRestore(nativePath(source).toStdString(), &error);
    emit operationNotice(ok ? tr("Restored catalog from %1").arg(source) : QString::fromStdString(error), !ok);
    loadCategories(-1);
    loadSelects();
    emit backupRestored(ok);
}

} // namespace ws::ui
