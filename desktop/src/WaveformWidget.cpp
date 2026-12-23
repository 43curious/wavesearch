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
}

void WaveformWidget::setPeaks(std::vector<float> peaks) {
    peaks_ = std::move(peaks);
    playhead_ = 0.0;
    selection_.reset();
    update();
}

void WaveformWidget::clear() {
    peaks_.clear();
    playhead_ = 0.0;
    selection_.reset();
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

double WaveformWidget::fractionForX(double x) const {
    if (width() <= 0) return 0.0;
    return std::clamp(x / static_cast<double>(width()), 0.0, 1.0);
}

void WaveformWidget::paintEvent(QPaintEvent*) {
    QPainter p(this);
    p.setRenderHint(QPainter::Antialiasing, true);

    const QRectF bounds = rect().adjusted(0.5, 0.5, -0.5, -0.5);
    p.fillRect(bounds, palette().base());
    p.setPen(palette().mid().color());
    p.drawRoundedRect(bounds, 6.0, 6.0);

    const double w = static_cast<double>(width());
    const double h = static_cast<double>(height());
    const double midY = h * 0.5;

    if (selection_) {
        const double x1 = selection_->first * w;
        const double x2 = selection_->second * w;
        QColor tint(kRoseAccent);
        tint.setAlpha(46);
        p.fillRect(QRectF(x1, 1.0, std::max(1.0, x2 - x1), h - 2.0), tint);
    }

    if (peaks_.empty()) {
        p.setPen(palette().placeholderText().color());
        p.drawText(rect(), Qt::AlignCenter, tr("Select a sound to preview its waveform"));
        return;
    }

    const QColor played(kRoseAccent);
    const QColor unplayed = palette().text().color();
    const double step = w / static_cast<double>(peaks_.size());
    const double barW = std::max(1.0, step * 0.72);
    const double playX = playhead_ * w;

    for (size_t i = 0; i < peaks_.size(); ++i) {
        const double x = static_cast<double>(i) * step;
        const double amp = std::clamp(static_cast<double>(peaks_[i]), 0.02, 1.0);
        const double halfH = amp * (h * 0.42);
        QColor c = (x <= playX) ? played : unplayed;
        if (x > playX) c.setAlpha(120);
        p.fillRect(QRectF(x, midY - halfH, barW, halfH * 2.0), c);
    }

    p.setPen(QPen(QColor(kRoseAccent), 1.5));
    p.drawLine(QPointF(playX, 2.0), QPointF(playX, h - 2.0));
}

void WaveformWidget::mousePressEvent(QMouseEvent* event) {
    if (event->button() != Qt::LeftButton || peaks_.empty()) return;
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
