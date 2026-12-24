#pragma once

#include <QByteArray>
#include <QHash>
#include <QMap>
#include <QMetaType>
#include <QSet>
#include <QString>
#include <QStringList>
#include <vector>

namespace ws::ui {

struct SavedCollection {
    QString name;
    qint64 startMs = -1; // -1 for the whole file.
    qint64 endMs = -1;
    bool operator==(const SavedCollection&) const = default;
};

struct FileSelects {
    QStringList tags;
    std::vector<SavedCollection> collections;
};

/// The catalog's annotations, read from the core's portable JSON export.
struct Selects {
    QSet<int> favourites;
    QMap<QString, int> tags; // Name to the number of sounds.
    QMap<QString, int> collections;
    QHash<int, FileSelects> files;

    static Selects parse(const QByteArray& json);
};

} // namespace ws::ui

Q_DECLARE_METATYPE(ws::ui::Selects)
