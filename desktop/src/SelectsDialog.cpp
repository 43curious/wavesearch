#include "SelectsDialog.hpp"

#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFormLayout>
#include <QGroupBox>
#include <QHBoxLayout>
#include <QInputDialog>
#include <QLabel>
#include <QVBoxLayout>
#include <algorithm>

namespace ws::ui {

namespace {
constexpr int kKindRole = Qt::UserRole;
constexpr int kNameRole = Qt::UserRole + 1;
constexpr int kStartRole = Qt::UserRole + 2;
constexpr int kEndRole = Qt::UserRole + 3;

QString seconds(qint64 ms) {
    return QLocale().toString(static_cast<double>(ms) / 1000.0, 'f', 2);
}

QListWidgetItem* addEntry(QListWidget* list, const QString& text, uint32_t kind, const QString& name) {
    auto* item = new QListWidgetItem(text, list);
    item->setData(kKindRole, kind);
    item->setData(kNameRole, name);
    return item;
}

/// Rebuilding a list must not move the user's selection.
template <typename Fill>
void refill(QListWidget* list, Fill fill) {
    const QString selected = list->currentItem() ? list->currentItem()->text() : QString();
    list->clear();
    fill();
    const auto matches = list->findItems(selected, Qt::MatchExactly);
    if (!selected.isEmpty() && !matches.isEmpty()) list->setCurrentItem(matches.first());
}
} // namespace

SelectsDialog::SelectsDialog(const std::vector<ws::SoundFile>& sounds,
                             std::optional<std::pair<qint64, qint64>> rangeMs, QWidget* parent)
    : QDialog(parent), rangeMs_(rangeMs) {
    for (const auto& sound : sounds) fileIds_.append(sound.fileId);
    setWindowTitle(tr("Tags, Collections & Selects"));
    resize(520, 560);
    auto* root = new QVBoxLayout(this);

    auto* soundBox = new QGroupBox(sounds.empty() ? tr("No sound selected")
        : sounds.size() == 1 ? QString::fromStdString(sounds.front().name) : tr("%1 sounds selected").arg(sounds.size()), this);
    soundBox->setEnabled(!sounds.empty());
    auto* soundLayout = new QVBoxLayout(soundBox);
    auto* form = new QFormLayout();
    const auto addRow = [&](const QString& label, const QString& placeholder, const QString& action) {
        auto* row = new QHBoxLayout();
        auto* edit = new QLineEdit(soundBox);
        edit->setPlaceholderText(placeholder);
        auto* button = new QPushButton(action, soundBox);
        button->setAutoDefault(false);
        button->setEnabled(false);
        row->addWidget(edit, 1);
        row->addWidget(button);
        form->addRow(label, row);
        connect(edit, &QLineEdit::textChanged, button, [button](const QString& text) { button->setEnabled(!text.trimmed().isEmpty()); });
        connect(edit, &QLineEdit::returnPressed, button, &QPushButton::click);
        return std::pair(edit, button);
    };
    const auto [tagEdit, addTag] = addRow(tr("Tag:"), tr("Tag name (e.g. metal, keeper)"), tr("Add Tag"));
    const auto [collectionEdit, addCollection] =
        addRow(tr("Collection:"), tr("Collection name (e.g. Trailer)"), rangeMs_ ? tr("Add Range") : sounds.size() > 1 ? tr("Add Sounds") : tr("Add Sound"));
    tagEdit_ = tagEdit;
    collectionEdit_ = collectionEdit;
    soundLayout->addLayout(form);
    if (rangeMs_) {
        soundLayout->addWidget(new QLabel(
            tr("New collections save the preview range, %1–%2 s.").arg(seconds(rangeMs_->first), seconds(rangeMs_->second)), soundBox));
    }
    saved_ = new QListWidget(soundBox);
    saved_->setAccessibleName(tr("Tags and collections of the selection"));
    soundLayout->addWidget(saved_);
    auto* savedRow = new QHBoxLayout();
    removeButton_ = new QPushButton(tr("Remove"), soundBox);
    useRangeButton_ = new QPushButton(tr("Use Range"), soundBox);
    savedRow->addWidget(removeButton_);
    savedRow->addWidget(useRangeButton_);
    savedRow->addStretch(1);
    soundLayout->addLayout(savedRow);
    root->addWidget(soundBox, 1);

    auto* allBox = new QGroupBox(tr("All tags and collections"), this);
    auto* allLayout = new QVBoxLayout(allBox);
    names_ = new QListWidget(allBox);
    names_->setAccessibleName(allBox->title());
    allLayout->addWidget(names_);
    auto* allRow = new QHBoxLayout();
    browseButton_ = new QPushButton(tr("Browse"), allBox);
    renameButton_ = new QPushButton(tr("Rename…"), allBox);
    auto* exportButton = new QPushButton(tr("Export JSON…"), allBox);
    auto* importButton = new QPushButton(tr("Import JSON…"), allBox);
    allRow->addWidget(browseButton_);
    allRow->addWidget(renameButton_);
    allRow->addStretch(1);
    allRow->addWidget(exportButton);
    allRow->addWidget(importButton);
    allLayout->addLayout(allRow);
    root->addWidget(allBox, 1);
    for (auto* button : findChildren<QPushButton*>()) button->setAutoDefault(false); // Return belongs to the text fields.

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Close, this);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    root->addWidget(buttons);

    connect(saved_, &QListWidget::currentItemChanged, this, &SelectsDialog::updateButtons);
    connect(names_, &QListWidget::currentItemChanged, this, &SelectsDialog::updateButtons);
    connect(names_, &QListWidget::itemDoubleClicked, browseButton_, &QPushButton::click);
    connect(addTag, &QPushButton::clicked, this, [this] {
        emit tagEdited(tagEdit_->text().trimmed(), true);
        tagEdit_->clear();
    });
    connect(addCollection, &QPushButton::clicked, this, [this] {
        SavedCollection collection{collectionEdit_->text().trimmed()};
        if (rangeMs_) std::tie(collection.startMs, collection.endMs) = *rangeMs_;
        emit collectionEdited(collection, true);
        collectionEdit_->clear();
    });
    connect(removeButton_, &QPushButton::clicked, this, [this] {
        const auto* item = saved_->currentItem();
        const QString name = item->data(kNameRole).toString();
        if (item->data(kKindRole).toUInt() == WS_SELECTS_TAG) emit tagEdited(name, false);
        else emit collectionEdited({name, item->data(kStartRole).toLongLong(), item->data(kEndRole).toLongLong()}, false);
    });
    connect(useRangeButton_, &QPushButton::clicked, this, [this] {
        const auto* item = saved_->currentItem();
        emit rangeRequested(item->data(kStartRole).toLongLong(), item->data(kEndRole).toLongLong());
        accept();
    });
    connect(browseButton_, &QPushButton::clicked, this, [this] {
        const auto* item = names_->currentItem();
        emit browseRequested(item->data(kKindRole).toUInt(), item->data(kNameRole).toString());
        accept();
    });
    connect(renameButton_, &QPushButton::clicked, this, [this] {
        const auto* item = names_->currentItem();
        const uint32_t kind = item->data(kKindRole).toUInt();
        const QString from = item->data(kNameRole).toString();
        bool accepted = false;
        const QString to = QInputDialog::getText(this, tr("Rename"), tr("New name (an existing name merges both):"),
                                                 QLineEdit::Normal, from, &accepted).trimmed();
        if (accepted && !to.isEmpty() && to != from) emit renameRequested(kind, from, to);
    });
    connect(exportButton, &QPushButton::clicked, this, [this] {
        const QString destination = QFileDialog::getSaveFileName(this, tr("Export Selects JSON"), {}, tr("JSON (*.json)"));
        if (!destination.isEmpty()) emit exportJsonRequested(destination);
    });
    connect(importButton, &QPushButton::clicked, this, [this] {
        const QString source = QFileDialog::getOpenFileName(this, tr("Import Selects JSON"), {}, tr("JSON (*.json)"));
        if (!source.isEmpty()) emit importJsonRequested(source);
    });
    updateButtons();
}

void SelectsDialog::setSelects(const Selects& selects) {
    refill(saved_, [&] {
        // Everything that at least one of the sounds has.
        FileSelects file;
        for (const int id : std::as_const(fileIds_)) {
            const FileSelects one = selects.files.value(id);
            for (const auto& tag : one.tags) if (!file.tags.contains(tag)) file.tags.append(tag);
            for (const auto& collection : one.collections)
                if (std::ranges::find(file.collections, collection) == file.collections.end()) file.collections.push_back(collection);
        }
        for (const auto& tag : file.tags) addEntry(saved_, tr("Tag: %1").arg(tag), WS_SELECTS_TAG, tag);
        for (const auto& collection : file.collections) {
            const QString range = collection.startMs < 0 ? tr("whole sound")
                                                         : tr("%1–%2 s").arg(seconds(collection.startMs), seconds(collection.endMs));
            auto* item = addEntry(saved_, tr("Collection: %1 (%2)").arg(collection.name, range), WS_SELECTS_COLLECTION, collection.name);
            item->setData(kStartRole, collection.startMs);
            item->setData(kEndRole, collection.endMs);
        }
    });
    refill(names_, [&] {
        for (auto it = selects.tags.cbegin(); it != selects.tags.cend(); ++it)
            addEntry(names_, tr("Tag: %1 (%2)").arg(it.key()).arg(it.value()), WS_SELECTS_TAG, it.key());
        for (auto it = selects.collections.cbegin(); it != selects.collections.cend(); ++it)
            addEntry(names_, tr("Collection: %1 (%2)").arg(it.key()).arg(it.value()), WS_SELECTS_COLLECTION, it.key());
    });
    updateButtons();
}

void SelectsDialog::updateButtons() {
    const auto* saved = saved_->currentItem();
    removeButton_->setEnabled(saved);
    useRangeButton_->setEnabled(saved && saved->data(kKindRole).toUInt() == WS_SELECTS_COLLECTION && saved->data(kStartRole).toLongLong() >= 0);
    browseButton_->setEnabled(names_->currentItem());
    renameButton_->setEnabled(names_->currentItem());
}

} // namespace ws::ui
