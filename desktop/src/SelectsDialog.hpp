#pragma once

#include "CoreBridge.hpp"

#include <QDialog>
#include <QLineEdit>
#include <QString>
#include <optional>

namespace ws::ui {

class SelectsDialog final : public QDialog {
    Q_OBJECT

public:
    explicit SelectsDialog(const std::optional<ws::SoundFile>& selectedFile, QWidget* parent = nullptr);

signals:
    void addTagRequested(int fileId, const QString& tag);
    void addCollectionRequested(int fileId, const QString& collection);
    void browseTagRequested(const QString& tag);
    void browseCollectionRequested(const QString& collection);
    void exportJsonRequested(const QString& filePath);
    void importJsonRequested(const QString& filePath);

private:
    QLineEdit* tagEdit_ = nullptr;
    QLineEdit* collectionEdit_ = nullptr;
};

} // namespace ws::ui
