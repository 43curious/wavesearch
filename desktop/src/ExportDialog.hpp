#pragma once

#include "AudioExporter.hpp"

#include <QCheckBox>
#include <QComboBox>
#include <QDialog>
#include <QDoubleSpinBox>
#include <QLineEdit>
#include <QSettings>

namespace ws::ui {

/// Chooses the format, fades and folder of an export, and remembers them.
class ExportDialog final : public QDialog {
    Q_OBJECT

public:
    /// `summary` says what will be exported, `channel` which one plays alone or -1; `settings` stores the choices.
    ExportDialog(const QString& summary, double speed, double semitones, int channel, QSettings& settings, QWidget* parent = nullptr);

    RenderSettings renderSettings() const;
    QString folder() const { return folder_->text(); }
    void accept() override;

private:
    QSettings& settings_;
    double speed_;
    double semitones_;
    int channel_;
    QCheckBox* processed_ = nullptr;
    QCheckBox* solo_ = nullptr;
    QDoubleSpinBox* fadeIn_ = nullptr;
    QDoubleSpinBox* fadeOut_ = nullptr;
    QComboBox* bits_ = nullptr;
    QComboBox* sampleRate_ = nullptr;
    QLineEdit* folder_ = nullptr;
};

} // namespace ws::ui
