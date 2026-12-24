#pragma once

#include "SerialWorker.hpp"
#include "Waveform.hpp"

#include <QAudioOutput>
#include <QBuffer>
#include <QImage>
#include <QMediaPlayer>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QTimer>
#include <atomic>
#include <memory>
#include <optional>
#include <utility>

namespace ws::ui {

/// Preview transport plus the selected file's waveform and spectrogram.
/// Speed and pitch are independent: speed keeps the pitch. A pitch shift or a
/// single channel plays a rendered copy of the same length, so positions never
/// change meaning.
class PreviewPlayer final : public QObject {
    Q_OBJECT

public:
    explicit PreviewPlayer(QObject* parent = nullptr);
    ~PreviewPlayer() override;

    void load(int fileId, const QString& filePath, bool autoplay = false);
    void clear();
    /// Cancels and drains file work, before the catalog closes or is replaced.
    void stopAnalysis();

    void togglePlayPause();
    void playFromSelectionStart();
    void seek(double fraction);
    void setVolume(double volume);
    void setPlaybackRate(double rate);
    void setPitch(double semitones);
    /// Plays one channel alone; -1 plays all. A new sound starts with all.
    void setSoloChannel(int channel);
    void setLooping(bool looping);
    void setSelection(std::optional<std::pair<double, double>> range);
    void setSpectrogramWanted(bool wanted);

    bool isPlaying() const;
    bool isAnalyzing() const { return analyzing_; }
    qint64 durationMs() const;
    double pitch() const { return semitones_; }
    int soloChannel() const { return channel_; }
    double playbackRate() const { return player_.playbackRate(); }

signals:
    void playheadChanged(double fraction, qint64 positionMs, qint64 durationMs);
    void playingChanged(bool playing);
    void waveformChanged(ws::ui::WaveformPtr waveform);
    void spectrogramChanged(QImage image);
    void analyzingChanged(bool analyzing);
    /// One name for each channel, possibly empty; no names for mono sounds.
    void channelsChanged(const QStringList& names);
    void soloChannelChanged(int channel);
    void failed(const QString& message);

private:
    friend class SelfCheck;
    using Token = std::shared_ptr<std::atomic<bool>>;
    static void cancel(Token& token);
    void setAnalyzing(bool analyzing);
    void requestSpectrogram();
    void updateSource();
    void renderCopy();
    void useSource(QByteArray wav);
    void tick();
    double progress() const;

    QMediaPlayer player_;
    QAudioOutput audio_;
    QTimer transport_;
    std::unique_ptr<QBuffer> rendered_;
    int fileId_ = 0;
    QString currentPath_;
    std::optional<std::pair<double, double>> selection_;
    bool looping_ = false;
    double semitones_ = 0.0;
    int channel_ = -1;
    // Applied once the next source has loaded.
    bool playWhenLoaded_ = false;
    qint64 resumeAtMs_ = 0;
    bool analyzing_ = false;
    bool spectrogramWanted_ = false;
    bool hasSpectrogram_ = false;
    Token fileToken_;
    Token renderToken_;
    SerialWorker analysis_;
    SerialWorker rendering_;
};

} // namespace ws::ui
