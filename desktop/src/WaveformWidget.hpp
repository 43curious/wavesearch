#pragma once

#include <QWidget>
#include <optional>
#include <utility>
#include <vector>

namespace ws::ui {

class WaveformWidget final : public QWidget {
    Q_OBJECT

public:
    explicit WaveformWidget(QWidget* parent = nullptr);

    void setPeaks(std::vector<float> peaks);
    void clear();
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
    double fractionForX(double x) const;

    std::vector<float> peaks_;
    double playhead_ = 0.0;
    std::optional<std::pair<double, double>> selection_;
    bool dragging_ = false;
    double dragStart_ = 0.0;
};

} // namespace ws::ui
