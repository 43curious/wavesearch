#pragma once

#include <QAudioOutput>
#include <QMediaPlayer>
#include <QObject>
#include <QString>
#include <optional>
#include <utility>

namespace ws::ui {

class PreviewPlayer final : public QObject {
    Q_OBJECT

public:
    explicit PreviewPlayer(QObject* parent = nullptr);

    void load(const QString& filePath, bool autoplay = false);
    void togglePlayPause();
    void playFromSelectionStart();
    void stop();
    void seek(double fraction);
    void setVolume(double volume);
    void setPlaybackRate(double rate);
    void setLooping(bool looping);
    void setSelection(std::optional<std::pair<double, double>> range);

    bool isPlaying() const;
    qint64 durationMs() const;

signals:
    void playheadChanged(double fraction, qint64 positionMs, qint64 durationMs);
    void playingChanged(bool playing);

private:
    QMediaPlayer player_;
    QAudioOutput audio_;
    QString currentPath_;
    std::optional<std::pair<double, double>> selection_;
    bool looping_ = false;
};

} // namespace ws::ui
