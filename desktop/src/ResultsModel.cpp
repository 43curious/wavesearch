#include "ResultsModel.hpp"

#include <QMimeData>
#include <QSet>
#include <QUrl>
#include <algorithm>
#include <cmath>

namespace ws::ui {

ResultsModel::ResultsModel(QObject* parent) : QAbstractTableModel(parent) {}

void ResultsModel::setResults(std::vector<SoundFile> files, const QHash<int, QString>& folderNames) {
    beginResetModel();
    files_ = std::move(files);
    folderNames_ = folderNames;
    metadata_.clear();
    endResetModel();
}

void ResultsModel::appendResults(std::vector<SoundFile> more) {
    if (more.empty()) return;
    const int first = static_cast<int>(files_.size());
    const int last = first + static_cast<int>(more.size()) - 1;
    beginInsertRows(QModelIndex(), first, last);
    files_.insert(files_.end(), std::make_move_iterator(more.begin()), std::make_move_iterator(more.end()));
    endInsertRows();
}

void ResultsModel::setMetadata(int fileId, const FileMetadata& meta) {
    metadata_.insert(fileId, meta);
    for (size_t i = 0; i < files_.size(); ++i) {
        if (files_[i].fileId == fileId) {
            const int row = static_cast<int>(i);
            emit dataChanged(index(row, FormatColumn), index(row, ChannelsColumn), {Qt::DisplayRole});
            break;
        }
    }
}

const SoundFile* ResultsModel::fileAt(int row) const {
    if (row < 0 || static_cast<size_t>(row) >= files_.size()) return nullptr;
    return &files_[static_cast<size_t>(row)];
}

int ResultsModel::rowCount(const QModelIndex& parent) const {
    return parent.isValid() ? 0 : static_cast<int>(files_.size());
}

int ResultsModel::columnCount(const QModelIndex& parent) const {
    return parent.isValid() ? 0 : ColumnCount;
}

QVariant ResultsModel::data(const QModelIndex& index, int role) const {
    if (!index.isValid() || index.row() < 0 || static_cast<size_t>(index.row()) >= files_.size()) return {};
    const auto& file = files_[static_cast<size_t>(index.row())];

    if (role == Qt::ToolTipRole) return QString::fromStdString(file.path);
    if (role == Qt::TextAlignmentRole) {
        if (index.column() == DurationColumn || index.column() == FormatColumn || index.column() == ChannelsColumn) {
            return QVariant(Qt::AlignRight | Qt::AlignVCenter);
        }
        return QVariant(Qt::AlignLeft | Qt::AlignVCenter);
    }
    if (role != Qt::DisplayRole) return {};

    switch (index.column()) {
    case NameColumn:
        return QString::fromStdString(file.name);
    case DurationColumn:
        return file.durationMs > 0 ? formatDuration(file.durationMs) : QStringLiteral("—");
    case FormatColumn: {
        auto it = metadata_.constFind(file.fileId);
        return it == metadata_.constEnd() ? QStringLiteral("—") : formatResolution(*it);
    }
    case ChannelsColumn: {
        auto it = metadata_.constFind(file.fileId);
        return (it != metadata_.constEnd() && it->channels) ? QString::number(*it->channels) : QStringLiteral("—");
    }
    case LibraryColumn:
        return folderNames_.value(file.folderId, QStringLiteral("Library %1").arg(file.folderId));
    default:
        return {};
    }
}

QVariant ResultsModel::headerData(int section, Qt::Orientation orientation, int role) const {
    if (orientation != Qt::Horizontal || role != Qt::DisplayRole) return {};
    switch (section) {
    case NameColumn: return tr("Name");
    case DurationColumn: return tr("Duration");
    case FormatColumn: return tr("Bit / kHz");
    case ChannelsColumn: return tr("Ch");
    case LibraryColumn: return tr("Library");
    default: return {};
    }
}

Qt::ItemFlags ResultsModel::flags(const QModelIndex& index) const {
    const auto base = QAbstractTableModel::flags(index);
    return index.isValid() ? (base | Qt::ItemIsDragEnabled) : base;
}

QStringList ResultsModel::mimeTypes() const {
    return {QStringLiteral("text/uri-list")};
}

QMimeData* ResultsModel::mimeData(const QModelIndexList& indexes) const {
    auto* mime = new QMimeData();
    QList<QUrl> urls;
    QSet<int> seenRows;
    for (const auto& idx : indexes) {
        if (!idx.isValid() || seenRows.contains(idx.row())) continue;
        seenRows.insert(idx.row());
        if (const auto* file = fileAt(idx.row())) {
            urls.append(QUrl::fromLocalFile(QString::fromStdString(file->path)));
        }
    }
    mime->setUrls(urls);
    return mime;
}

QString ResultsModel::formatDuration(int durationMs) {
    const int totalSeconds = std::max(0, durationMs) / 1000;
    const int minutes = totalSeconds / 60;
    const int seconds = totalSeconds % 60;
    return QStringLiteral("%1:%2").arg(minutes).arg(seconds, 2, 10, QLatin1Char('0'));
}

QString ResultsModel::formatResolution(const FileMetadata& meta) {
    if (!meta.sampleRate) return QStringLiteral("—");
    const double khz = static_cast<double>(*meta.sampleRate) / 1000.0;
    const QString rateText = (std::abs(std::round(khz) - khz) < 0.05)
        ? QString::number(static_cast<int>(std::round(khz)))
        : QString::number(khz, 'f', 1);
    if (meta.bitDepth && *meta.bitDepth > 0) {
        return QStringLiteral("%1/%2").arg(*meta.bitDepth).arg(rateText);
    }
    return QStringLiteral("—/%1").arg(rateText);
}

} // namespace ws::ui
