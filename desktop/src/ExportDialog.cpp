#include "ExportDialog.hpp"

#include <QDialogButtonBox>
#include <QDir>
#include <QFileDialog>
#include <QFormLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QMessageBox>
#include <QPushButton>
#include <QStandardPaths>

namespace ws::ui {

ExportDialog::ExportDialog(const QString& summary, double speed, double semitones, int channel, QSettings& settings, QWidget* parent)
    : QDialog(parent), settings_(settings), speed_(speed), semitones_(semitones), channel_(channel) {
    setWindowTitle(tr("Export"));
    auto* form = new QFormLayout(this);
    auto* label = new QLabel(summary, this);
    label->setTextFormat(Qt::PlainText);
    label->setWordWrap(true);
    form->addRow(label);

    const bool changed = speed != 1.0 || semitones != 0.0;
    processed_ = new QCheckBox(changed ? tr("Apply the preview's speed (%1×) and pitch (%2 st)").arg(speed).arg(semitones)
                                       : tr("The preview plays at its original speed and pitch"), this);
    processed_->setChecked(changed);
    processed_->setEnabled(changed);
    form->addRow(processed_);
    solo_ = new QCheckBox(tr("Only the channel playing (%1)").arg(channel + 1), this);
    solo_->setChecked(channel >= 0);
    solo_->setVisible(channel >= 0);
    form->addRow(solo_);

    const auto fade = [&](const char* key) {
        auto* box = new QDoubleSpinBox(this);
        box->setRange(0, 30);
        box->setDecimals(2);
        box->setSingleStep(0.05);
        box->setSuffix(tr(" s"));
        box->setValue(settings_.value(QLatin1String(key), 0.0).toDouble());
        return box;
    };
    fadeIn_ = fade("exportFadeIn");
    fadeOut_ = fade("exportFadeOut");
    form->addRow(tr("Fade in:"), fadeIn_);
    form->addRow(tr("Fade out:"), fadeOut_);

    bits_ = new QComboBox(this);
    bits_->addItem(tr("WAV, 16-bit"), 16);
    bits_->addItem(tr("WAV, 24-bit"), 24);
    bits_->addItem(tr("WAV, 32-bit float"), 32);
    bits_->setCurrentIndex(std::max(0, bits_->findData(settings_.value(QStringLiteral("exportBits"), 24).toInt())));
    form->addRow(tr("Format:"), bits_);
    sampleRate_ = new QComboBox(this);
    sampleRate_->addItem(tr("Same as the file"), 0);
    for (const int rate : {44'100, 48'000, 88'200, 96'000, 192'000}) sampleRate_->addItem(tr("%1 kHz").arg(QLocale().toString(rate / 1000.0)), rate);
    sampleRate_->setCurrentIndex(std::max(0, sampleRate_->findData(settings_.value(QStringLiteral("exportSampleRate"), 0).toInt())));
    form->addRow(tr("Sample rate:"), sampleRate_);

    const QString music = QStandardPaths::writableLocation(QStandardPaths::MusicLocation);
    folder_ = new QLineEdit(settings_.value(QStringLiteral("exportFolder"), QDir(music).filePath(QStringLiteral("WaveSearch"))).toString(), this);
    auto* choose = new QPushButton(tr("Choose…"), this);
    connect(choose, &QPushButton::clicked, this, [this] {
        const QString chosen = QFileDialog::getExistingDirectory(this, tr("Export Folder"), folder());
        if (!chosen.isEmpty()) folder_->setText(chosen);
    });
    auto* row = new QHBoxLayout();
    row->addWidget(folder_, 1);
    row->addWidget(choose);
    form->addRow(tr("Folder:"), row);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Cancel, this);
    buttons->addButton(tr("Export"), QDialogButtonBox::AcceptRole);
    connect(buttons, &QDialogButtonBox::accepted, this, &ExportDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    form->addRow(buttons);
}

RenderSettings ExportDialog::renderSettings() const {
    const bool changes = processed_->isChecked();
    return {changes ? speed_ : 1.0, changes ? semitones_ : 0.0, fadeIn_->value(), fadeOut_->value(),
            sampleRate_->currentData().toInt(), bits_->currentData().toInt(), solo_->isChecked() ? channel_ : -1};
}

void ExportDialog::accept() {
    if (!QDir::isAbsolutePath(folder()) || !QDir().mkpath(folder())) {
        QMessageBox::warning(this, tr("Export"), tr("The export folder could not be created."));
        return;
    }
    settings_.setValue(QStringLiteral("exportFadeIn"), fadeIn_->value());
    settings_.setValue(QStringLiteral("exportFadeOut"), fadeOut_->value());
    settings_.setValue(QStringLiteral("exportBits"), bits_->currentData());
    settings_.setValue(QStringLiteral("exportSampleRate"), sampleRate_->currentData());
    settings_.setValue(QStringLiteral("exportFolder"), folder());
    QDialog::accept();
}

} // namespace ws::ui
