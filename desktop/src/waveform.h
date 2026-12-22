// Exact waveform analysis through the core, its catalog cache, and the item
// that draws it.
#pragma once
#include "core.h"
#include "pcm.h"

#include <QQuickPaintedItem>
#include <optional>

struct Waveform {
    int channels = 0;
    int buckets = 0;
    std::vector<WSWaveformPeak> peaks; // channel-major
    std::optional<double> lufs;
    std::optional<double> samplePeak;
};
using WaveformPtr = std::shared_ptr<const Waveform>;

namespace waveforms {

struct Outcome {
    DecodeStatus status = DecodeStatus::Failed;
    WaveformPtr waveform;
    QString error;
};

// The stored detailed tier, or the universal one, or null.
WaveformPtr cached(int fileId, bool detailedOnly);
// Decodes, analyzes and stores tiers when the catalog identity still matches.
Outcome analyze(const SoundFile &file, bool detailed, const PcmCancelled &cancelled);

} // namespace waveforms

class WaveformItem : public QQuickPaintedItem {
    Q_OBJECT
    QML_ELEMENT
    Q_PROPERTY(QColor color MEMBER color_ NOTIFY changed)
    Q_PROPERTY(QColor playedColor MEMBER playedColor_ NOTIFY changed)
    Q_PROPERTY(qreal progress MEMBER progress_ NOTIFY changed)
public:
    explicit WaveformItem(QQuickItem *parent = nullptr);
    void paint(QPainter *painter) override;
    Q_INVOKABLE void showWaveformOf(QObject *player);

signals:
    void changed();

private:
    QColor color_{Qt::gray};
    QColor playedColor_{Qt::white};
    qreal progress_ = 0;
    WaveformPtr waveform_;
};
