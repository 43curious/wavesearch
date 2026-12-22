#include "results.h"

#include "pcm.h"

#include <QDir>
#include <QFileInfo>
#include <atomic>

namespace {
constexpr int pageSize = 200;
constexpr int searchLimit = 500;

QVector<SoundFile> convert(const std::vector<WSResult> &rows, int count)
{
    QVector<SoundFile> files;
    files.reserve(count);
    for (int i = 0; i < count; ++i) files.append(core::soundFile(rows[size_t(i)]));
    return files;
}
} // namespace

Results::Results(QObject *parent) : QAbstractListModel(parent)
{
    typing_.setSingleShot(true);
    typing_.setInterval(60);
    connect(&typing_, &QTimer::timeout, this, &Results::begin);
}

Results::~Results() { stop(); }

int Results::rowCount(const QModelIndex &parent) const { return parent.isValid() ? 0 : int(files_.size()); }

QVariant Results::data(const QModelIndex &index, int role) const
{
    if (!checkIndex(index, CheckIndexOption::IndexIsValid)) return {};
    const SoundFile &file = files_[index.row()];
    switch (role) {
    case IdRole: return file.id;
    case Qt::DisplayRole:
    case NameRole: return file.name;
    case FolderPathRole: return QDir::toNativeSeparators(QFileInfo(file.path).path());
    case DurationRole: return file.durationMs;
    case FavouriteRole: return favourites_.contains(file.id);
    default: return {};
    }
}

QHash<int, QByteArray> Results::roleNames() const
{
    return {{IdRole, "fileId"}, {NameRole, "name"}, {FolderPathRole, "folderPath"}, {DurationRole, "durationMs"}, {FavouriteRole, "favourite"}};
}

const SoundFile *Results::file(int row) const { return row >= 0 && row < files_.size() ? &files_[row] : nullptr; }

int Results::rowOf(int fileId) const
{
    for (int i = 0; i < files_.size(); ++i)
        if (files_[i].id == fileId) return i;
    return -1;
}

void Results::setQuery(const QString &query)
{
    if (query_ == query) return;
    query_ = query;
    exampleId_ = 0;
    examplePath_.clear();
    exampleName_.clear();
    emit requestChanged();
    typing_.start();
}

void Results::setFolderId(int id)
{
    if (folderId_ == id) return;
    folderId_ = id;
    emit requestChanged();
    begin();
}

void Results::setFavouritesOnly(bool on)
{
    if (favouritesOnly_ == on) return;
    favouritesOnly_ = on;
    emit requestChanged();
    begin();
}

void Results::setFolders(const QVector<int> &ids)
{
    if (folders_ == ids) return;
    folders_ = ids;
    begin();
}

void Results::findSimilar(int row)
{
    const SoundFile *source = file(row);
    if (!source) return;
    exampleId_ = source->id;
    examplePath_ = source->path;
    exampleName_ = source->name;
    emit requestChanged();
    begin();
}

void Results::searchByFile(const QUrl &url)
{
    const QFileInfo source(url.toLocalFile());
    if (!source.isFile()) {
        emit failed(tr("Choose an audio file to search by example"));
        return;
    }
    exampleId_ = 0;
    examplePath_ = source.absoluteFilePath();
    exampleName_ = source.fileName();
    emit requestChanged();
    begin();
}

void Results::clearExample()
{
    if (examplePath_.isEmpty()) return;
    exampleId_ = 0;
    examplePath_.clear();
    exampleName_.clear();
    emit requestChanged();
    begin();
}

void Results::start()
{
    running_ = true;
    worker_.post([this] {
        QSet<int> favourites;
        const core::Query query;
        std::vector<WSResult> rows(1000);
        for (int after = 0;;) {
            const int count = ws_selects_list_v1(query.get(), WS_SELECTS_FAVOURITE, nullptr, -1, after, rows.data(), int(rows.size()));
            for (int i = 0; i < count; ++i) favourites.insert(rows[size_t(i)].file_id);
            if (count < int(rows.size())) break;
            after = rows.back().file_id;
        }
        QMetaObject::invokeMethod(this, [this, favourites] {
            favourites_ = favourites;
            if (!files_.isEmpty()) emit dataChanged(index(0), index(int(files_.size()) - 1), {FavouriteRole});
        });
    });
    begin();
}

void Results::stop()
{
    running_ = false;
    typing_.stop();
    cancel();
    worker_.drain();
}

void Results::refresh() { begin(); }

void Results::cancel()
{
    ++requestId_;
    if (!active_) return;
    active_->cancelled = true;
    active_->query.cancel();
    active_.reset();
}

void Results::setSearching(bool on)
{
    if (searching_ == on) return;
    searching_ = on;
    emit searchingChanged();
}

Results::Page Results::runText(const core::Query &query, const Request &request, bool lexical)
{
    std::vector<WSResult> rows(searchLimit);
    const int count = ws_search_v2(query.get(), request.text.toUtf8().constData(), request.folder, rows.data(), searchLimit,
                                   lexical ? WS_SEARCH_LEXICAL_ONLY : WS_SEARCH_HYBRID);
    if (count < 0) return {{}, false, count == WS_QUERY_CANCELLED, core::lastError()};
    return {convert(rows, count), false, false, {}};
}

Results::Page Results::runBrowse(const core::Query &query, const Request &request, const SoundFile *after)
{
    std::vector<WSResult> rows(pageSize + 1); // One extra row reveals another page.
    if (request.favourites) {
        const int count = ws_selects_list_v1(query.get(), WS_SELECTS_FAVOURITE, nullptr, request.folder, after ? after->id : 0, rows.data(), pageSize + 1);
        if (count < 0) return {{}, false, count == WS_QUERY_CANCELLED, core::lastError()};
        return {convert(rows, std::min(count, pageSize)), count > pageSize, false, {}};
    }
    // The core pages one library at a time, so "all" walks them in order.
    const QVector<int> folders = request.folder >= 0 ? QVector<int>{request.folder} : request.folders;
    Page page;
    for (qsizetype at = after ? std::max<qsizetype>(0, folders.indexOf(after->folderId)) : 0; at < folders.size(); ++at) {
        const bool resume = after && after->folderId == folders[at];
        const QByteArray name = resume ? after->name.toUtf8() : QByteArray();
        const int room = pageSize - int(page.files.size());
        const int count = ws_list_folder_page_v2(query.get(), folders[at], resume ? name.constData() : nullptr, resume ? after->id : 0, rows.data(), room + 1);
        if (count < 0) return {{}, false, count == WS_QUERY_CANCELLED, core::lastError()};
        page.files += convert(rows, std::min(count, room));
        if (count > room) {
            page.hasMore = true;
            break;
        }
    }
    return page;
}

Results::Page Results::runExample(const core::Query &query, const Request &request, const std::atomic<bool> &cancelled)
{
    std::vector<WSExampleResult> rows(pageSize);
    for (WSExampleResult &row : rows) row.struct_size = sizeof(row);
    const QByteArray path = core::nativePath(request.examplePath);
    int count = WS_EXAMPLE_NOT_ANALYZED;
    if (request.exampleId > 0) count = ws_search_by_example_id_v1(query.get(), request.exampleId, request.folder, rows.data(), pageSize);
    if (count == WS_EXAMPLE_NOT_ANALYZED) {
        if (ws_core_decodes_path(path.constData())) {
            count = ws_search_by_example_v2(query.get(), path.constData(), request.folder, rows.data(), pageSize);
        } else {
            PcmClip clip;
            const DecodeResult decoded = clip.open(request.examplePath, [&] { return cancelled.load(); });
            if (decoded.status != DecodeStatus::Ok) return {{}, false, decoded.status == DecodeStatus::Cancelled, decoded.error};
            if (clip.samples().empty()) return {{}, false, false, tr("This example is too long. Use a shorter sound.")};
            count = ws_search_by_example_pcm_v2(query.get(), clip.samples().data(), uint64_t(clip.info().frames), uint32_t(clip.info().channels),
                                                uint32_t(clip.info().sampleRate), request.folder, rows.data(), pageSize);
        }
    }
    if (count < 0) return {{}, false, count == WS_QUERY_CANCELLED, core::lastError()};
    Page page;
    for (int i = 0; i < count; ++i) page.files.append(core::soundFile(rows[size_t(i)].result));
    return page;
}

void Results::begin()
{
    typing_.stop();
    cancel();
    if (!running_) return;
    const quint64 id = requestId_;
    active_ = std::make_shared<Active>();
    setSearching(true);
    const Request request{query_.trimmed(), folderId_, favouritesOnly_, exampleId_, examplePath_, folders_};
    worker_.post([this, id, request, active = active_] {
        auto reply = [&](Page page, bool final) {
            QMetaObject::invokeMethod(this, [this, id, page = std::move(page), final] { publish(id, page, false, final); });
        };
        if (active->cancelled) return;
        if (!request.examplePath.isEmpty()) return reply(runExample(active->query, request, active->cancelled), true);
        if (request.text.isEmpty() || request.favourites) return reply(runBrowse(active->query, request, nullptr), true);
        const bool refines = ws_search_needs_refinement(request.text.toUtf8().constData()) != 0;
        Page lexical = runText(active->query, request, true);
        const bool usable = !lexical.cancelled && lexical.error.isEmpty();
        reply(std::move(lexical), !refines || !usable);
        if (refines && usable && !active->cancelled) reply(runText(active->query, request, false), true);
    });
}

bool Results::canFetchMore(const QModelIndex &parent) const { return !parent.isValid() && hasMore_ && !searching_; }

void Results::fetchMore(const QModelIndex &parent)
{
    if (!canFetchMore(parent) || files_.isEmpty() || !active_) return;
    setSearching(true);
    const Request request{{}, folderId_, favouritesOnly_, 0, {}, folders_};
    worker_.post([this, id = requestId_, request, after = files_.last(), active = active_] {
        Page page = runBrowse(active->query, request, &after);
        QMetaObject::invokeMethod(this, [this, id, page = std::move(page)] { publish(id, page, true, true); });
    });
}

void Results::publish(quint64 id, Page page, bool append, bool final)
{
    if (id != requestId_) return; // A newer request replaced this one.
    if (final) setSearching(false);
    if (page.cancelled) return;
    error_ = page.error;
    if (!append) {
        beginResetModel();
        files_ = std::move(page.files);
        endResetModel();
    } else if (!page.files.isEmpty()) {
        beginInsertRows({}, int(files_.size()), int(files_.size() + page.files.size()) - 1);
        files_ += page.files;
        endInsertRows();
    }
    hasMore_ = page.hasMore;
    emit loaded();
}

void Results::edit(int fileId, uint32_t kind, const QString &name, bool on)
{
    worker_.post([this, fileId, kind, name, on] {
        const bool saved = ws_selects_edit_v1(fileId, kind, kind == WS_SELECTS_FAVOURITE ? nullptr : name.toUtf8().constData(), -1, -1, on) == 0;
        const QString error = saved ? QString() : core::lastError();
        QMetaObject::invokeMethod(this, [this, fileId, kind, on, saved, error] {
            if (!saved) return void(emit failed(tr("Could not save the change: %1").arg(error)));
            if (kind != WS_SELECTS_FAVOURITE) return;
            if (on) favourites_.insert(fileId);
            else favourites_.remove(fileId);
            if (const int row = rowOf(fileId); row >= 0) emit dataChanged(index(row), index(row), {FavouriteRole});
        });
    });
}

void Results::toggleFavourite(int row)
{
    if (const SoundFile *source = file(row)) edit(source->id, WS_SELECTS_FAVOURITE, {}, !favourites_.contains(source->id));
}

void Results::addTag(int row, const QString &tag)
{
    if (const SoundFile *source = file(row); source && !tag.trimmed().isEmpty()) edit(source->id, WS_SELECTS_TAG, tag.trimmed(), true);
}
