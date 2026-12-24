#include "MetadataDialog.hpp"

#include <QDialogButtonBox>
#include <QFormLayout>
#include <QJsonDocument>
#include <QLabel>
#include <QPushButton>
#include <QSignalBlocker>

namespace ws::ui {

namespace {
struct Category {
    QString id, category, subcategory;
};

const QList<Category>& categories() {
    static const QList<Category> all = [] {
        QList<Category> list;
        for (const QString& line : QString::fromUtf8(ws_ucs_categories_v1()).split(QLatin1Char('\n'), Qt::SkipEmptyParts)) {
            const QStringList parts = line.split(QLatin1Char('\t'));
            if (parts.size() == 3) list.append({parts[0], parts[1], parts[2].trimmed()});
        }
        return list;
    }();
    return all;
}
} // namespace

MetadataDialog::MetadataDialog(const std::vector<SoundFile>& sounds, const QJsonObject& stored, QWidget* parent)
    : QDialog(parent), path_(sounds.size() == 1 ? QString::fromStdString(sounds.front().path) : QString()), stored_(stored) {
    const bool several = sounds.size() != 1;
    setWindowTitle(tr("Edit Metadata"));
    resize(480, 0);
    auto* form = new QFormLayout(this);
    auto* summary = new QLabel(several ? tr("%1 sounds. Fields left empty stay as they are.").arg(sounds.size())
                                       : QString::fromStdString(sounds.front().name), this);
    summary->setTextFormat(Qt::PlainText);
    summary->setWordWrap(true);
    form->addRow(summary);

    description_ = new QPlainTextEdit(stored.value(QLatin1String("description")).toString(), this);
    description_->setTabChangesFocus(true);
    description_->setMaximumHeight(72);
    form->addRow(tr("Description:"), description_);
    const auto line = [&](const QString& label, const char* key) {
        auto* edit = new QLineEdit(stored.value(QLatin1String(key)).toString(), this);
        lines_.append({QLatin1String(key), edit});
        form->addRow(label, edit);
        connect(edit, &QLineEdit::textChanged, this, &MetadataDialog::updateName);
    };
    line(tr("FX name:"), "fxName");
    category_ = new QComboBox(this);
    category_->addItem(several ? tr("Leave as it is") : tr("None"));
    for (const auto& entry : categories())
        if (category_->itemText(category_->count() - 1) != entry.category) category_->addItem(entry.category);
    subcategory_ = new QComboBox(this);
    for (const auto& entry : categories())
        if (entry.id == stored.value(QLatin1String("catId")).toString()) category_->setCurrentText(entry.category);
    fillSubcategories();
    if (const int index = subcategory_->findData(stored.value(QLatin1String("catId")).toString()); index >= 0) subcategory_->setCurrentIndex(index);
    form->addRow(tr("UCS category:"), category_);
    form->addRow(tr("UCS subcategory:"), subcategory_);
    line(tr("Keywords:"), "keywords");
    line(tr("Notes:"), "notes");
    line(tr("Library:"), "library");
    line(tr("Creator:"), "creatorId");
    line(tr("Source:"), "sourceId");

    rename_ = new QCheckBox(this);
    form->addRow(rename_);
    auto* note = new QLabel(tr("This changes the original files. Their audio stays exactly the same."), this);
    note->setWordWrap(true);
    form->addRow(note);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Cancel, this);
    buttons->addButton(several ? tr("Change %1 Files").arg(sounds.size()) : tr("Change File"), QDialogButtonBox::AcceptRole);
    connect(buttons, &QDialogButtonBox::accepted, this, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    form->addRow(buttons);

    connect(category_, &QComboBox::currentIndexChanged, this, [this] {
        fillSubcategories();
        updateName();
    });
    connect(subcategory_, &QComboBox::currentIndexChanged, this, &MetadataDialog::updateName);
    updateName();
}

void MetadataDialog::fillSubcategories() {
    const QSignalBlocker blocker(subcategory_);
    subcategory_->clear();
    if (category_->currentIndex() > 0) {
        for (const auto& entry : categories())
            if (entry.category == category_->currentText()) subcategory_->addItem(QStringLiteral("%1 (%2)").arg(entry.subcategory, entry.id), entry.id);
    }
    subcategory_->setEnabled(subcategory_->count() > 0);
}

void MetadataDialog::updateName() {
    if (!rename_) return;
    if (path_.isEmpty()) {
        rename_->setText(tr("Rename the files with their Universal Category System names"));
        return;
    }
    const QByteArray json = QJsonDocument(entered()).toJson(QJsonDocument::Compact);
    const auto name = Engine::ucsName(path_.toStdString(), json.toStdString());
    rename_->setText(name ? tr("Rename the file to %1").arg(QString::fromStdString(*name)) : tr("Rename the file with its UCS name (needs a category)"));
    rename_->setEnabled(name.has_value());
    if (!name) rename_->setChecked(false);
}

QJsonObject MetadataDialog::entered() const {
    QJsonObject fields{{QStringLiteral("description"), description_->toPlainText().trimmed()},
                       {QStringLiteral("catId"), subcategory_->currentData().toString()}};
    for (const auto& [key, edit] : lines_) fields.insert(key, edit->text().trimmed());
    return fields;
}

QJsonObject MetadataDialog::changes() const {
    QJsonObject fields = entered();
    for (const QString& key : fields.keys())
        if (fields.value(key).toString() == stored_.value(key).toString().trimmed()) fields.remove(key);
    return fields;
}

QString MetadataDialog::explain(const QString& error) {
    if (error == QLatin1String("MetadataNotEditable")) return tr("WaveSearch can only write metadata into standard WAV files.");
    if (error == QLatin1String("IncompleteUCSName")) return tr("A UCS name needs a category.");
    if (error == QLatin1String("PathAlreadyExists")) return tr("Another file already has that name.");
    if (error == QLatin1String("StaleContentIdentity")) return tr("The file changed after it was indexed. Re-index its library first.");
    if (error == QLatin1String("AccessDenied") || error == QLatin1String("PermissionDenied")) return tr("The file is read-only.");
    return error;
}

} // namespace ws::ui
