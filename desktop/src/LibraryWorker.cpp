#include "LibraryWorker.hpp"
#include "HostAudioDecoder.hpp"

#include <QFile>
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
    if (ok) (void)engine_.hostAudioSetEnabled(true);
    emit catalogOpened(ok, QString::fromStdString(error));
    if (ok) {
        refreshStatus();
        loadCategories(-1);
    }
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
    loadCategories(-1);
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
    loadCategories(-1);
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

void LibraryWorker::runSelectsBrowse(quint64 token, uint32_t kind, const QString& name, int folderId) {
    auto handle = std::make_shared<ws::QueryHandle>();
    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_) activeQuery_->cancel();
        activeQuery_ = handle;
    }

    auto page = engine_.listBySelects(*handle, kind, name.toStdString(), folderId);
    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_ == handle) activeQuery_.reset();
    }
    if (page.cancelled) return;
    emit searchFinished(token, page.files, page.hasMore, QString::fromStdString(page.error));
}

void LibraryWorker::runExampleSearch(quint64 token, int fileId, const QString& path, int folderId) {
    auto handle = std::make_shared<ws::QueryHandle>();
    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_) activeQuery_->cancel();
        activeQuery_ = handle;
    }

    ws::SearchPage page;
    if (fileId > 0) {
        page = engine_.searchByExampleId(*handle, fileId, folderId);
    }
    if ((fileId <= 0 || page.notAnalyzed) && !path.isEmpty() && ws::Engine::coreDecodesPath(path.toStdString())) {
        page = engine_.searchByExamplePath(*handle, path.toStdString(), folderId);
    } else if (page.notAnalyzed && page.error.empty()) {
        page.error = "This file has not been acoustically analyzed yet";
    }

    {
        QMutexLocker lock(&queryMutex_);
        if (activeQuery_ == handle) activeQuery_.reset();
    }
    if (page.cancelled) return;
    emit searchFinished(token, page.files, false, QString::fromStdString(page.error));
}

void LibraryWorker::loadCategories(int folderId) {
    emit categoriesLoaded(engine_.categories(folderId));
}

void LibraryWorker::loadWaveform(quint64 token, int fileId, const QString& path) {
    auto peaks = engine_.waveformPreview(path.toStdString(), 256);
    emit waveformLoaded(token, fileId, std::move(peaks));
}

void LibraryWorker::toggleFavourite(int fileId, bool enabled) {
    std::string error;
    if (!engine_.setFavourite(fileId, enabled, &error)) {
        emit operationNotice(QString::fromStdString(error), true);
    }
}

void LibraryWorker::addTag(int fileId, const QString& tag) {
    std::string error;
    if (engine_.editTag(fileId, tag.toStdString(), true, &error)) {
        emit operationNotice(tr("Added tag \"%1\"").arg(tag), false);
    } else {
        emit operationNotice(QString::fromStdString(error), true);
    }
}

void LibraryWorker::addCollection(int fileId, const QString& name, qint64 startMs, qint64 endMs) {
    std::string error;
    if (engine_.editCollection(fileId, name.toStdString(), startMs, endMs, true, &error)) {
        emit operationNotice(tr("Saved to collection \"%1\"").arg(name), false);
    } else {
        emit operationNotice(QString::fromStdString(error), true);
    }
}

void LibraryWorker::exportSelectsJson(const QString& destination) {
    std::string error;
    auto json = engine_.exportSelectsJson(&error);
    if (!json) {
        emit operationNotice(QString::fromStdString(error), true);
        return;
    }
    QFile file(destination);
    if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        emit operationNotice(tr("Could not write %1").arg(destination), true);
        return;
    }
    file.write(json->data(), static_cast<qint64>(json->size()));
    file.close();
    emit operationNotice(tr("Exported selects to %1").arg(destination), false);
}

void LibraryWorker::importSelectsJson(const QString& source) {
    QFile file(source);
    if (!file.open(QIODevice::ReadOnly)) {
        emit operationNotice(tr("Could not read %1").arg(source), true);
        return;
    }
    const QByteArray data = file.read(16 * 1024 * 1024 + 1);
    if (data.size() > 16 * 1024 * 1024) {
        emit operationNotice(tr("Selects JSON exceeds 16 MiB limit"), true);
        return;
    }
    std::string error;
    if (engine_.importSelectsJson(std::string(data.constData(), static_cast<size_t>(data.size())), &error)) {
        emit operationNotice(tr("Imported selects from %1").arg(source), false);
    } else {
        emit operationNotice(QString::fromStdString(error), true);
    }
}

void LibraryWorker::refineNextHostAudio(int folderId) {
    const uint64_t gen = ws::Engine::refinementGeneration();
    auto item = engine_.hostAudioNext(folderId, 0);
    if (!item) return;
    const QString path = QString::fromStdString(item->path);
    if (!QFile::exists(path)) return;
    const DecodedPcm pcm = decodeCompressedAudio(path);
    if (pcm.frames <= 0) {
        (void)engine_.hostAudioFail(*item, pcm.error.toStdString());
        refreshStatus();
        return;
    }
    std::string error;
    if (!engine_.hostAudioPublishPcm(*item, pcm.interleaved.data(), pcm.frames,
                                     pcm.channels, pcm.sampleRate, gen, &error)) {
        (void)engine_.hostAudioFail(*item, error.empty() ? "HostAudioPublishFailed" : error);
    } else {
        (void)engine_.flushAcousticGroups();
    }
    refreshStatus();
}

void LibraryWorker::createBackup(const QString& destination) {
    std::string error;
    if (engine_.backupCreate(destination.toStdString(), &error)) {
        emit operationNotice(tr("Backup saved to %1").arg(destination), false);
    } else {
        emit operationNotice(QString::fromStdString(error), true);
    }
}

void LibraryWorker::restoreBackup(const QString& source) {
    std::string error;
    if (engine_.backupRestore(source.toStdString(), &error)) {
        emit operationNotice(tr("Restored catalog from %1").arg(source), false);
        refreshStatus();
        loadCategories(-1);
    } else {
        emit operationNotice(QString::fromStdString(error), true);
    }
}

void LibraryWorker::refreshStatus() {
    if (auto status = engine_.refinementStatus()) {
        emit statusUpdated(*status);
    }
}

} // namespace ws::ui
