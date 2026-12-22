#include "library.h"

#include <QDir>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QStorageInfo>

namespace {
constexpr int maxSubtrees = 64; // Beyond this one complete walk is cheaper.

// An unplugged drive can leave an empty mount directory behind. Scanning that
// would drop the whole library, so the mount point has to match as well.
bool isMissing(const Folder &folder)
{
    return !QFileInfo(folder.path).isDir() || (!folder.volume.isEmpty() && QStorageInfo(folder.path).rootPath() != folder.volume);
}

bool contains(const QString &outer, const QString &inner)
{
#ifdef Q_OS_WIN
    constexpr auto sensitivity = Qt::CaseInsensitive;
#else
    constexpr auto sensitivity = Qt::CaseSensitive;
#endif
    return outer.compare(inner, sensitivity) == 0 || inner.startsWith(outer.endsWith(u'/') ? outer : outer + u'/', sensitivity);
}
} // namespace

Library::Library(SerialWorker &worker, QSettings &settings, QObject *parent)
    : QAbstractListModel(parent), worker_(worker), settings_(settings)
{
    settle_.setSingleShot(true);
    settle_.setInterval(2000);
    connect(&settle_, &QTimer::timeout, this, &Library::scanNext);
    availability_.setInterval(5000);
    connect(&availability_, &QTimer::timeout, this, &Library::refreshAvailability);
    for (const auto &value : QJsonDocument::fromJson(settings_.value(QStringLiteral("libraries")).toByteArray()).array()) {
        const QJsonObject saved = value.toObject();
        Folder folder;
        folder.id = saved[u"id"].toInt();
        folder.path = saved[u"path"].toString();
        folder.volume = saved[u"volume"].toString();
        if (folder.id > 0 && !folder.path.isEmpty()) folders_.append(folder);
    }
}

Library::~Library() { stop(); }

void Library::start()
{
    running_ = true;
    for (Folder &folder : folders_) {
        folder.missing = isMissing(folder);
        folder.count = std::max(0, ws_folder_count(folder.id));
        if (folder.missing) continue;
        watch(folder);
        pending_[folder.id].full = true; // Catch up on changes made while closed.
    }
    if (!folders_.isEmpty()) emit dataChanged(index(0), index(int(folders_.size()) - 1));
    availability_.start();
    emit foldersChanged();
    scanNext();
}

void Library::stop()
{
    running_ = false;
    settle_.stop();
    availability_.stop();
    watchers_.clear(); // joins callback threads
    pending_.clear();
    ws_cancel_indexing();
}

int Library::rowCount(const QModelIndex &parent) const { return parent.isValid() ? 0 : int(folders_.size()); }

QVariant Library::data(const QModelIndex &index, int role) const
{
    if (!checkIndex(index, CheckIndexOption::IndexIsValid)) return {};
    const Folder &folder = folders_[index.row()];
    switch (role) {
    case IdRole: return folder.id;
    case Qt::DisplayRole:
    case NameRole: {
        const QString name = QDir(folder.path).dirName();
        return name.isEmpty() ? QDir::toNativeSeparators(folder.path) : name;
    }
    case PathRole: return QDir::toNativeSeparators(folder.path);
    case CountRole: return folder.count;
    case MissingRole: return folder.missing;
    case ScanningRole: return folder.scanning;
    default: return {};
    }
}

QHash<int, QByteArray> Library::roleNames() const
{
    return {{IdRole, "folderId"}, {NameRole, "name"}, {PathRole, "path"}, {CountRole, "count"}, {MissingRole, "missing"}, {ScanningRole, "scanning"}};
}

QVector<int> Library::ids() const
{
    QVector<int> ids;
    for (const Folder &folder : folders_) ids.append(folder.id);
    return ids;
}

QVector<int> Library::available() const
{
    QVector<int> ids;
    for (const Folder &folder : folders_)
        if (!folder.missing) ids.append(folder.id);
    return ids;
}

int Library::row(int id) const
{
    for (int i = 0; i < folders_.size(); ++i)
        if (folders_[i].id == id) return i;
    return -1;
}

void Library::changed(int row) { emit dataChanged(index(row), index(row)); }

void Library::save()
{
    QJsonArray saved;
    for (const Folder &folder : folders_) saved.append(QJsonObject{{QStringLiteral("id"), folder.id}, {QStringLiteral("path"), folder.path}, {QStringLiteral("volume"), folder.volume}});
    settings_.setValue(QStringLiteral("libraries"), QJsonDocument(saved).toJson(QJsonDocument::Compact));
}

bool Library::add(const QUrl &url)
{
    const QString path = QFileInfo(url.toLocalFile()).canonicalFilePath();
    if (path.isEmpty() || !QFileInfo(path).isDir()) {
        emit failed(tr("This folder is not available"));
        return false;
    }
    int id = 1;
    for (const Folder &folder : std::as_const(folders_)) {
        // The catalog stores each file once, so libraries cannot overlap.
        if (contains(folder.path, path) || contains(path, folder.path)) {
            emit failed(tr("This folder overlaps the library “%1”").arg(QDir(folder.path).dirName()));
            return false;
        }
        id = std::max(id, folder.id + 1);
    }
    // IDs are never reused, even after a removal.
    id = std::max(id, settings_.value(QStringLiteral("nextLibraryId"), 1).toInt());
    settings_.setValue(QStringLiteral("nextLibraryId"), id + 1);
    Folder folder;
    folder.id = id;
    folder.path = path;
    folder.volume = QStorageInfo(path).rootPath();
    beginInsertRows({}, int(folders_.size()), int(folders_.size()));
    folders_.append(folder);
    endInsertRows();
    save();
    watch(folder);
    pending_[id].full = true;
    emit foldersChanged();
    scanNext();
    return true;
}

void Library::remove(int id)
{
    const int index = row(id);
    if (index < 0) return;
    watchers_.erase(id);
    pending_.remove(id);
    if (active_ == id) ws_cancel_indexing();
    beginRemoveRows({}, index, index);
    folders_.removeAt(index);
    endRemoveRows();
    save();
    emit foldersChanged();
    worker_.post([this, id] {
        const QString error = ws_remove_folder(id) == 0 ? QString() : core::lastError();
        QMetaObject::invokeMethod(this, [this, error] {
            if (!error.isEmpty()) emit failed(tr("Could not remove the library: %1").arg(error));
            emit catalogChanged();
        });
    });
}

void Library::rescan(int id)
{
    refreshAvailability();
    if (const int index = row(id); index >= 0 && !folders_[index].missing) {
        pending_[id].full = true;
        scanNext();
    }
}

void Library::refreshAvailability()
{
    bool any = false;
    for (int i = 0; i < folders_.size(); ++i) {
        Folder &folder = folders_[i];
        const bool missing = isMissing(folder);
        if (missing == folder.missing) continue;
        folder.missing = missing;
        any = true;
        if (missing) {
            watchers_.erase(folder.id);
            pending_.remove(folder.id);
        } else {
            watch(folder);
            pending_[folder.id].full = true;
            settle_.start();
        }
        changed(i);
    }
    if (any) emit foldersChanged();
}

void Library::watch(const Folder &folder)
{
    const int id = folder.id;
    const QString root = folder.path;
    QString error;
    auto watcher = DirectoryWatcher::create(root, [this, id, root](const WatchEvent &event) {
        const QString relative = event.directory.isEmpty() ? QString() : QDir(root).relativeFilePath(event.directory);
        QMetaObject::invokeMethod(this, [this, id, relative] { enqueue(id, relative); });
    }, &error);
    if (watcher) watchers_[id] = std::move(watcher);
    else if (watchProblem_ != error) {
        watchProblem_ = error;
        emit watchProblemChanged();
    }
}

void Library::enqueue(int id, const QString &directory)
{
    if (!running_ || row(id) < 0) return;
    Pending &pending = pending_[id];
    // Root-level changes and ambiguous events need the complete walk.
    if (directory.isEmpty() || directory == u"." || directory.startsWith(u"..") || pending.directories.size() >= maxSubtrees) pending.full = true;
    else pending.directories.insert(directory);
    if (!settle_.isActive()) settle_.start(); // Do not let steady writes postpone it.
}

void Library::scanNext()
{
    if (!running_ || active_ != 0 || pending_.isEmpty()) return;
    auto next = pending_.upperBound(lastScanned_);
    if (next == pending_.end()) next = pending_.begin();
    const int id = next.key();
    const Pending work = next.value();
    pending_.erase(next);
    const int index = row(id);
    if (index < 0 || isMissing(folders_[index])) return scanNext();
    active_ = lastScanned_ = id;
    folders_[index].scanning = true;
    changed(index);
    emit scanningChanged();
    worker_.post([this, id, work, path = core::nativePath(folders_[index].path)] {
        int code;
        if (work.full) {
            code = ws_index_folder_ex(id, path.constData(), WS_INDEX_FAST);
        } else {
            QList<QByteArray> names;
            std::vector<const char *> pointers;
            for (const QString &directory : work.directories) names.append(directory.toUtf8());
            for (const QByteArray &name : std::as_const(names)) pointers.push_back(name.constData());
            code = ws_index_subtrees_v1(id, path.constData(), pointers.data(), uint32_t(pointers.size()), WS_INDEX_FAST);
        }
        const QString error = code == 0 ? QString() : core::lastError();
        const int count = ws_folder_count(id);
        QMetaObject::invokeMethod(this, [this, id, code, error, count, full = work.full] {
            active_ = 0;
            if (const int index = row(id); index >= 0) {
                folders_[index].scanning = false;
                if (count >= 0) folders_[index].count = count;
                changed(index);
                if (code != 0 && error != u"Cancelled") {
                    if (full) emit failed(tr("Could not scan “%1”: %2").arg(QDir(folders_[index].path).dirName(), error));
                    else enqueue(id, {}); // Partial hints may be stale; walk everything once.
                }
            }
            emit scanningChanged();
            if (code == 0) emit catalogChanged();
            if (!settle_.isActive()) scanNext();
        });
    });
}
