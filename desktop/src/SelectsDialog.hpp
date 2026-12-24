#pragma once

#include "CoreBridge.hpp"
#include "Selects.hpp"

#include <QDialog>
#include <QLineEdit>
#include <QList>
#include <QListWidget>
#include <QPushButton>
#include <QString>
#include <optional>
#include <vector>
#include <utility>

namespace ws::ui {

/// Edits the selected sounds' tags and collections, and every name in use.
/// The owner applies each request and answers with setSelects.
class SelectsDialog final : public QDialog {
    Q_OBJECT

public:
    /// `rangeMs` is the preview range of the only sound, saved with new collections.
    SelectsDialog(const std::vector<ws::SoundFile>& sounds, std::optional<std::pair<qint64, qint64>> rangeMs,
                  QWidget* parent = nullptr);

    void setSelects(const Selects& selects);

signals:
    void tagEdited(const QString& tag, bool enabled);
    void collectionEdited(const ws::ui::SavedCollection& collection, bool enabled);
    void renameRequested(uint32_t kind, const QString& from, const QString& to);
    void browseRequested(uint32_t kind, const QString& name);
    void rangeRequested(qint64 startMs, qint64 endMs);
    void exportJsonRequested(const QString& filePath);
    void importJsonRequested(const QString& filePath);

private:
    void updateButtons();

    QList<int> fileIds_;
    const std::optional<std::pair<qint64, qint64>> rangeMs_;
    QLineEdit* tagEdit_ = nullptr;
    QLineEdit* collectionEdit_ = nullptr;
    QListWidget* saved_ = nullptr; // The selected sounds' annotations.
    QListWidget* names_ = nullptr; // Every tag and collection in the catalog.
    QPushButton* removeButton_ = nullptr;
    QPushButton* useRangeButton_ = nullptr;
    QPushButton* browseButton_ = nullptr;
    QPushButton* renameButton_ = nullptr;
};

} // namespace ws::ui
