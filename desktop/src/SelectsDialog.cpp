#include "SelectsDialog.hpp"

#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFormLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QPushButton>
#include <QVBoxLayout>

namespace ws::ui {

SelectsDialog::SelectsDialog(const std::optional<ws::SoundFile>& selectedFile, QWidget* parent)
    : QDialog(parent) {
    setWindowTitle(tr("Tags, Collections & Selects"));
    resize(460, 260);

    auto* root = new QVBoxLayout(this);

    auto* header = new QLabel(
        selectedFile
            ? tr("Selected sound: %1").arg(QString::fromStdString(selectedFile->name))
            : tr("Select a sound in results to tag it, or browse/import/export below."),
        this);
    header->setWordWrap(true);
    root->addWidget(header);

    auto* form = new QFormLayout();

    auto* tagRow = new QHBoxLayout();
    tagEdit_ = new QLineEdit(this);
    tagEdit_->setPlaceholderText(tr("Tag name (e.g. metal, keeper)"));
    auto* addTagBtn = new QPushButton(tr("Add Tag"), this);
    addTagBtn->setEnabled(selectedFile.has_value());
    auto* browseTagBtn = new QPushButton(tr("Browse"), this);
    tagRow->addWidget(tagEdit_, 1);
    tagRow->addWidget(addTagBtn);
    tagRow->addWidget(browseTagBtn);
    form->addRow(tr("Tag:"), tagRow);

    auto* colRow = new QHBoxLayout();
    collectionEdit_ = new QLineEdit(this);
    collectionEdit_->setPlaceholderText(tr("Collection name (e.g. Trailer)"));
    auto* addColBtn = new QPushButton(tr("Add"), this);
    addColBtn->setEnabled(selectedFile.has_value());
    auto* browseColBtn = new QPushButton(tr("Browse"), this);
    colRow->addWidget(collectionEdit_, 1);
    colRow->addWidget(addColBtn);
    colRow->addWidget(browseColBtn);
    form->addRow(tr("Collection:"), colRow);

    root->addLayout(form);

    auto* ioRow = new QHBoxLayout();
    auto* exportBtn = new QPushButton(tr("Export Selects JSON…"), this);
    auto* importBtn = new QPushButton(tr("Import Selects JSON…"), this);
    ioRow->addWidget(exportBtn);
    ioRow->addWidget(importBtn);
    ioRow->addStretch(1);
    root->addLayout(ioRow);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Close, this);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    root->addWidget(buttons);

    connect(addTagBtn, &QPushButton::clicked, this, [this, selectedFile] {
        const QString tag = tagEdit_->text().trimmed();
        if (selectedFile && !tag.isEmpty()) emit addTagRequested(selectedFile->fileId, tag);
    });
    connect(browseTagBtn, &QPushButton::clicked, this, [this] {
        const QString tag = tagEdit_->text().trimmed();
        if (!tag.isEmpty()) {
            emit browseTagRequested(tag);
            accept();
        }
    });
    connect(addColBtn, &QPushButton::clicked, this, [this, selectedFile] {
        const QString name = collectionEdit_->text().trimmed();
        if (selectedFile && !name.isEmpty()) emit addCollectionRequested(selectedFile->fileId, name);
    });
    connect(browseColBtn, &QPushButton::clicked, this, [this] {
        const QString name = collectionEdit_->text().trimmed();
        if (!name.isEmpty()) {
            emit browseCollectionRequested(name);
            accept();
        }
    });
    connect(exportBtn, &QPushButton::clicked, this, [this] {
        const QString dest = QFileDialog::getSaveFileName(this, tr("Export Selects JSON"), {}, tr("JSON (*.json)"));
        if (!dest.isEmpty()) emit exportJsonRequested(dest);
    });
    connect(importBtn, &QPushButton::clicked, this, [this] {
        const QString src = QFileDialog::getOpenFileName(this, tr("Import Selects JSON"), {}, tr("JSON (*.json)"));
        if (!src.isEmpty()) emit importJsonRequested(src);
    });
}

} // namespace ws::ui
