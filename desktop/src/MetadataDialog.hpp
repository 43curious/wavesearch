#pragma once

#include "CoreBridge.hpp"

#include <QCheckBox>
#include <QComboBox>
#include <QDialog>
#include <QJsonObject>
#include <QLineEdit>
#include <QPlainTextEdit>
#include <vector>

namespace ws::ui {

/// Edits the descriptive metadata stored inside WAV files.
class MetadataDialog final : public QDialog {
    Q_OBJECT

public:
    /// `stored` holds the single sound's fields; several sounds start blank,
    /// and only what is filled in changes.
    MetadataDialog(const std::vector<SoundFile>& sounds, const QJsonObject& stored, QWidget* parent = nullptr);

    /// Only the fields that differ from the stored ones.
    QJsonObject changes() const;
    bool renames() const { return rename_->isChecked(); }

    /// Human wording for the core's refusals.
    static QString explain(const QString& error);

private:
    friend class SelfCheck;
    void fillSubcategories();
    void updateName();
    QJsonObject entered() const;

    QString path_; // Empty for several sounds.
    QJsonObject stored_;
    QPlainTextEdit* description_ = nullptr;
    QList<std::pair<QString, QLineEdit*>> lines_;
    QComboBox* category_ = nullptr;
    QComboBox* subcategory_ = nullptr;
    QCheckBox* rename_ = nullptr;
};

} // namespace ws::ui
