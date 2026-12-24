#include "WaveformWidget.hpp"

#include <QMouseEvent>
#include <QPainter>
#include <algorithm>
#include <cmath>

namespace ws::ui {

namespace {
constexpr QRgb kRoseAccent = 0xed5487;
} // namespace

WaveformWidget::WaveformWidget(QWidget* parent) : QWidget(parent) {
    setMinimumHeight(110);
    setCursor(Qt::PointingHandCursor);
    setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
    setAccessibleName(tr("Waveform"));
}

void WaveformWidget::setWaveform(WaveformPtr waveform) {
    waveform_ = std::move(waveform);
    if (!waveform_) {
        playhead_ = 0.0;
        setSelection(std::nullopt);
    }
    update();
}

void WaveformWidget::setSpectrogram(const QImage& levels) {
    if (levels.isNull()) {
        spectrogram_ = {};
    } else {
        // Levels become palette entries: transparent, then rose, then near white.
        QList<QRgb> colors(256);
        const QColor rose(kRoseAccent);
        for (int i = 0; i < 256; ++i) {
            const double level = i / 255.0;
            const double white = std::clamp((level - 0.65) / 0.35, 0.0, 1.0);
            const auto mix = [&](int channel) { return static_cast<int>(channel + (255 - channel) * white * 0.85); };
            colors[i] = qRgba(mix(rose.red()), mix(rose.green()), mix(rose.blue()),
                              static_cast<int>(255 * std::clamp((level - 0.15) / 0.5, 0.0, 1.0)));
        }
        QImage indexed(levels.constBits(), levels.width(), levels.height(), levels.bytesPerLine(), QImage::Format_Indexed8);
        indexed.setColorTable(colors);
        spectrogram_ = indexed.convertToFormat(QImage::Format_ARGB32_Premultiplied); // Copies the borrowed bytes.
    }
    update();
}

void WaveformWidget::setShowsSpectrogram(bool shows) {
    showsSpectrogram_ = shows;
    setAccessibleName(shows ? tr("Spectrogram") : tr("Waveform"));
    update();
}

void WaveformWidget::setPlayhead(double fraction) {
    playhead_ = std::clamp(fraction, 0.0, 1.0);
    update();
}

void WaveformWidget::setSelection(std::optional<std::pair<double, double>> range) {
    if (range) {
        const double a = std::clamp(std::min(range->first, range->second), 0.0, 1.0);
        const double b = std::clamp(std::max(range->first, range->second), 0.0, 1.0);
        selection_ = (b - a > 0.002) ? std::make_optional(std::make_pair(a, b)) : std::nullopt;
    } else {
        selection_.reset();
    }
    emit selectionChanged(selection_);
    update();
}

void WaveformWidget::markIn() {
    const double upper = selection_ ? selection_->second : 1.0;
    setSelection(std::make_pair(playhead_, playhead_ < upper ? upper : 1.0));
}

void WaveformWidget::markOut() {
    const double lower = selection_ ? selection_->first : 0.0;
    setSelection(std::make_pair(playhead_ > lower ? lower : 0.0, playhead_));
}

void WaveformWidget::paintWaveform(QPainter& painter) const {
    const int columns = std::max(1, width());
    const double lane = static_cast<double>(height()) / waveform_->channels;
    const QColor played(kRoseAccent);
    QColor unplayed = palette().text().color();
    unplayed.setAlpha(120);
    for (int channel = 0; channel < waveform_->channels; ++channel) {
        const WSWaveformPeak* peaks =
            waveform_->peaks.data() + static_cast<size_t>(channel) * static_cast<size_t>(waveform_->buckets);
        const double middle = lane * (channel + 0.5);
        for (int x = 0; x < columns; ++x) {
            const int first = static_cast<int>(static_cast<qint64>(x) * waveform_->buckets / columns);
            const int last = std::max(first + 1, static_cast<int>(static_cast<qint64>(x + 1) * waveform_->buckets / columns));
            float low = 0.0f, high = 0.0f;
            for (int bucket = first; bucket < last; ++bucket) {
                low = std::min(low, peaks[bucket].minimum);
                high = std::max(high, peaks[bucket].maximum);
            }
            const double top = middle - std::min(high, 1.0f) * lane * 0.45;
            const double bottom = middle - std::max(low, -1.0f) * lane * 0.45;
            painter.fillRect(QRectF(x, top, 1.0, std::max(1.0, bottom - top)),
                             static_cast<double>(x) / columns < playhead_ ? played : unplayed);
        }
    }
}

double WaveformWidget::fractionForX(double x) const {
    if (width() <= 0) return 0.0;
    return std::clamp(x / static_cast<double>(width()), 0.0, 1.0);
}

void WaveformWidget::paintEvent(QPaintEvent*) {
    QPainter p(this);
    p.setRenderHint(QPainter::Antialiasing, true);

    const QRectF bounds = QRectF(rect()).adjusted(0.5, 0.5, -0.5, -0.5);
    p.fillRect(bounds, palette().base());
    p.setPen(palette().mid().color());
    p.drawRoundedRect(bounds, 6.0, 6.0);

    const double w = static_cast<double>(width());
    const double h = static_cast<double>(height());

    if (!waveform_) {
        p.setPen(palette().placeholderText().color());
        p.drawText(rect(), Qt::AlignCenter, tr("Select a sound to preview its waveform"));
        return;
    }

    if (showsSpectrogram_) {
        p.setRenderHint(QPainter::SmoothPixmapTransform, true);
        p.fillRect(bounds.adjusted(1, 1, -1, -1), QColor(0x18, 0x14, 0x1c)); // Levels need a dark ground in either theme.
        if (!spectrogram_.isNull()) p.drawImage(bounds.adjusted(1, 1, -1, -1), spectrogram_);
    } else {
        paintWaveform(p);
    }

    if (selection_) {
        const double x1 = selection_->first * w;
        const double x2 = selection_->second * w;
        QColor tint(kRoseAccent);
        tint.setAlpha(46);
        p.fillRect(QRectF(x1, 1.0, std::max(1.0, x2 - x1), h - 2.0), tint);
    }

    const double playX = playhead_ * w;
    p.setPen(QPen(QColor(kRoseAccent), 1.5));
    p.drawLine(QPointF(playX, 2.0), QPointF(playX, h - 2.0));
}

void WaveformWidget::mousePressEvent(QMouseEvent* event) {
    if (event->button() != Qt::LeftButton || !waveform_) return;
    dragging_ = true;
    dragStart_ = fractionForX(event->position().x());
}

void WaveformWidget::mouseMoveEvent(QMouseEvent* event) {
    if (!dragging_) return;
    const double current = fractionForX(event->position().x());
    if (std::abs(current - dragStart_) > 0.008) {
        setSelection(std::make_pair(dragStart_, current));
    }
}

void WaveformWidget::mouseReleaseEvent(QMouseEvent* event) {
    if (!dragging_ || event->button() != Qt::LeftButton) return;
    dragging_ = false;
    const double end = fractionForX(event->position().x());
    if (std::abs(end - dragStart_) <= 0.008) {
        if (selection_ && (end < selection_->first || end > selection_->second)) {
            setSelection(std::nullopt);
        }
        emit seekRequested(end);
    }
}

} // namespace ws::ui
