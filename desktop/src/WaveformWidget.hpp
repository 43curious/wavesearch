#pragma once

#include "Waveform.hpp"

#include <QImage>
#include <QWidget>
#include <optional>
#include <utility>

namespace ws::ui {

class WaveformWidget final : public QWidget {
    Q_OBJECT

public:
    explicit WaveformWidget(QWidget* parent = nullptr);

    /// A null waveform means no sound is selected, and clears the selection.
    void setWaveform(WaveformPtr waveform);
    void setSpectrogram(const QImage& levels);
    void setShowsSpectrogram(bool shows);
    void setPlayhead(double fraction);
    void setSelection(std::optional<std::pair<double, double>> range);
    std::optional<std::pair<double, double>> selection() const { return selection_; }
    void markIn();
    void markOut();

signals:
    void seekRequested(double fraction);
    void selectionChanged(std::optional<std::pair<double, double>> range);

protected:
    void paintEvent(QPaintEvent* event) override;
    void mousePressEvent(QMouseEvent* event) override;
    void mouseMoveEvent(QMouseEvent* event) override;
    void mouseReleaseEvent(QMouseEvent* event) override;

private:
    void paintWaveform(QPainter& painter) const;
    double fractionForX(double x) const;

    WaveformPtr waveform_;
    QImage spectrogram_;
    bool showsSpectrogram_ = false;
    double playhead_ = 0.0;
    std::optional<std::pair<double, double>> selection_;
    bool dragging_ = false;
    double dragStart_ = 0.0;
};

} // namespace ws::ui
