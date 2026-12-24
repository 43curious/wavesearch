#include "Selects.hpp"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

namespace ws::ui {

Selects Selects::parse(const QByteArray& json) {
    Selects result;
    const auto sources = QJsonDocument::fromJson(json).object()[u"sources"].toArray();
    for (const auto& value : sources) {
        const QJsonObject source = value.toObject();
        const int id = source[u"file_id"].toInt(); // Null for sounds that are not indexed.
        FileSelects file;
        for (const auto& tag : source[u"tags"].toArray()) {
            file.tags.append(tag.toString());
            ++result.tags[tag.toString()];
        }
        QSet<QString> names;
        for (const auto& entry : source[u"collections"].toArray()) {
            const QJsonObject collection = entry.toObject();
            file.collections.push_back({collection[u"name"].toString(), collection[u"start_ms"].toInteger(-1),
                                        collection[u"end_ms"].toInteger(-1)});
            names.insert(collection[u"name"].toString());
        }
        for (const auto& name : names) ++result.collections[name];
        if (id <= 0) continue;
        if (source[u"favourite"].toBool()) result.favourites.insert(id);
        if (!file.tags.isEmpty() || !file.collections.empty()) result.files.insert(id, std::move(file));
    }
    return result;
}

} // namespace ws::ui
