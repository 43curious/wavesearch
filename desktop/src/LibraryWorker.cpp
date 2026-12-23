#include "LibraryWorker.hpp"

#include <QMutexLocker>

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
    const bool ok = engine_.open(dbPath.toStdString(), &error);
    emit catalogOpened(ok, QString::fromStdString(error));
    if (ok) refreshStatus();
}

void LibraryWorker::closeCatalog() {
    cancelActiveQuery();
    ws::Engine::cancelIndexing();
    ws::Engine::cancelRefinement();
    engine_.close();
}

void LibraryWorker::indexFolder(int folderId, const QString& rootPath, bool deep) {
    std::string error;
    const uint32_t flags = deep ? WS_INDEX_DEEP : WS_INDEX_FAST;
    const bool ok = engine_.indexFolder(folderId, rootPath.toStdString(), flags, &error);
    const int count = ok ? engine_.folderCount(folderId) : -1;
    emit folderIndexed(folderId, count, ok ? QString() : QString::fromStdString(error));
    refreshStatus();
}

void LibraryWorker::indexSubtree(int folderId, const QString& rootPath, const QString& relativeDir) {
    std::string error;
    const bool ok = relativeDir.isEmpty()
        ? engine_.indexFolder(folderId, rootPath.toStdString(), WS_INDEX_FAST, &error)
        : engine_.indexSubtrees(folderId, rootPath.toStdString(), {relativeDir.toStdString()}, WS_INDEX_FAST, &error);
    const int count = ok ? engine_.folderCount(folderId) : -1;
    emit folderIndexed(folderId, count, ok ? QString() : QString::fromStdString(error));
    refreshStatus();
}

void LibraryWorker::removeFolder(int folderId) {
    std::string error;
    const bool ok = engine_.removeFolder(folderId, &error);
    emit folderRemoved(folderId, ok ? QString() : QString::fromStdString(error));
    refreshStatus();
}

void LibraryWorker::runSearch(quint64 token, const QString& queryText, int folderId, bool favouritesOnly) {
    auto handle = std::make_shared<ws::QueryHandle>();
    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_) activeQuery_->cancel();
        activeQuery_ = handle;
    }

    ws::SearchPage page;
    const QString trimmed = queryText.trimmed();
    if (favouritesOnly) {
        page = engine_.listFavourites(*handle, folderId);
    } else if (trimmed.isEmpty() && folderId >= 0) {
        page = engine_.listFolderPage(*handle, folderId, {}, 0);
    } else if (!trimmed.isEmpty()) {
        page = engine_.search(*handle, trimmed.toStdString(), folderId, false);
    }

    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_ == handle) activeQuery_.reset();
    }

    if (page.cancelled) return;
    emit searchFinished(token, page.files, page.hasMore, QString::fromStdString(page.error));

    const size_t inspectLimit = std::min<size_t>(page.files.size(), 64);
    for (size_t i = 0; i < inspectLimit; ++i) {
        if (auto meta = engine_.fileMetadata(page.files[i].fileId)) {
            emit metadataLoaded(page.files[i].fileId, *meta);
        }
    }
}

void LibraryWorker::loadWaveform(quint64 token, int fileId, const QString& path) {
    auto peaks = engine_.waveformPreview(path.toStdString(), 256);
    emit waveformLoaded(token, fileId, std::move(peaks));
}

void LibraryWorker::toggleFavourite(int fileId, bool enabled) {
    std::string error;
    (void)engine_.setFavourite(fileId, enabled, &error);
}

void LibraryWorker::createBackup(const QString& destination) {
    std::string error;
    if (engine_.backupCreate(destination.toStdString(), &error)) {
        emit backupCompleted(tr("Backup saved to %1").arg(destination), false);
    } else {
        emit backupCompleted(QString::fromStdString(error), true);
    }
}

void LibraryWorker::restoreBackup(const QString& source) {
    std::string error;
    if (engine_.backupRestore(source.toStdString(), &error)) {
        emit backupCompleted(tr("Restored catalog from %1").arg(source), false);
        refreshStatus();
    } else {
        emit backupCompleted(QString::fromStdString(error), true);
    }
}

void LibraryWorker::refreshStatus() {
    if (auto status = engine_.refinementStatus()) {
        emit statusUpdated(*status);
    }
}

} // namespace ws::ui
