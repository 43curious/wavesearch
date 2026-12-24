#pragma once

#include "CoreBridge.hpp"

#include <QAbstractTableModel>
#include <QHash>
#include <QString>
#include <vector>

namespace ws::ui {

class ResultsModel final : public QAbstractTableModel {
    Q_OBJECT

public:
    enum Column {
        NameColumn = 0,
        DurationColumn,
        FormatColumn,
        ChannelsColumn,
        DateColumn,
        LibraryColumn,
        ColumnCount,
    };

    explicit ResultsModel(QObject* parent = nullptr);

    void setResults(std::vector<SoundFile> files, const QHash<int, QString>& folderNames);
    void appendResults(std::vector<SoundFile> more);
    void setMetadata(int fileId, const FileMetadata& meta);

    const SoundFile* fileAt(int row) const;
    int rowOf(int fileId) const { return rows_.value(fileId, -1); }
    /// The WS_SORT_* order of a column, relevance for those without one.
    static uint32_t sortOf(int column);
    int rowCount(const QModelIndex& parent = QModelIndex()) const override;
    int columnCount(const QModelIndex& parent = QModelIndex()) const override;
    QVariant data(const QModelIndex& index, int role = Qt::DisplayRole) const override;
    QVariant headerData(int section, Qt::Orientation orientation, int role = Qt::DisplayRole) const override;
    Qt::ItemFlags flags(const QModelIndex& index) const override;
    QStringList mimeTypes() const override;
    QMimeData* mimeData(const QModelIndexList& indexes) const override;

private:
    static QString formatDuration(int durationMs);
    static QString formatResolution(const FileMetadata& meta);

    std::vector<SoundFile> files_;
    QHash<int, int> rows_; // By file ID.
    QHash<int, QString> folderNames_;
    QHash<int, FileMetadata> metadata_;
};

} // namespace ws::ui
