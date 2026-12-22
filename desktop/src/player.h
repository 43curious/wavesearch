// Preview transport, the temporary in/out range and the selected waveform.
#pragma once
#include "waveform.h"

#include <QAudioOutput>
#include <QMediaPlayer>
#include <QTimer>
#include <atomic>

class Player : public QObject {
    Q_OBJECT
    Q_PROPERTY(int fileId READ fileId NOTIFY fileChanged)
    Q_PROPERTY(QString name READ name NOTIFY fileChanged)
    Q_PROPERTY(QString error READ error NOTIFY errorChanged)
    Q_PROPERTY(bool playing READ playing NOTIFY playingChanged)
    Q_PROPERTY(bool analyzing READ analyzing NOTIFY waveformChanged)
    Q_PROPERTY(qint64 duration READ duration NOTIFY durationChanged)
    Q_PROPERTY(qreal rangeStart READ rangeStart NOTIFY rangeChanged)
    Q_PROPERTY(qreal rangeEnd READ rangeEnd NOTIFY rangeChanged)
    Q_PROPERTY(bool hasRange READ hasRange NOTIFY rangeChanged)
    Q_PROPERTY(bool loop MEMBER loop_ NOTIFY optionsChanged)
    Q_PROPERTY(qreal rate READ rate WRITE setRate NOTIFY optionsChanged)
    Q_PROPERTY(bool keepPitch READ keepPitch WRITE setKeepPitch NOTIFY optionsChanged)
    Q_PROPERTY(qreal volume READ volume WRITE setVolume NOTIFY optionsChanged)
    Q_PROPERTY(QString loudness READ loudness NOTIFY waveformChanged)
public:
    explicit Player(QObject *parent = nullptr);
    ~Player() override;

    int fileId() const { return file_.id; }
    QString name() const { return file_.name; }
    const SoundFile &file() const { return file_; }
    QString error() const { return error_; }
    bool playing() const { return media_.isPlaying(); }
    bool analyzing() const { return analyzing_; }
    qint64 duration() const { return media_.duration(); }
    qreal rangeStart() const { return rangeStart_; }
    qreal rangeEnd() const { return rangeEnd_; }
    bool hasRange() const { return rangeEnd_ > rangeStart_; }
    qreal rate() const { return media_.playbackRate(); }
    bool keepPitch() const { return media_.pitchCompensation(); }
    qreal volume() const { return output_.volume(); }
    QString loudness() const;
    WaveformPtr waveform() const { return waveform_; }

    void setRate(qreal rate);
    void setKeepPitch(bool on);
    void setVolume(qreal volume);
    void select(const SoundFile &file, bool autoplay);
    void clear();
    void stopAnalysis(); // cancels and drains, before the catalog closes

    Q_INVOKABLE void togglePlay();
    Q_INVOKABLE void playFromStart();
    Q_INVOKABLE void seek(qreal fraction);
    Q_INVOKABLE void nudge(int milliseconds);
    Q_INVOKABLE void setRange(qreal start, qreal end);
    Q_INVOKABLE void markIn();
    Q_INVOKABLE void markOut();
    Q_INVOKABLE void clearRange();
    Q_INVOKABLE qreal progress() const; // polled per frame while playing

signals:
    void fileChanged();
    void errorChanged();
    void playingChanged();
    void durationChanged();
    void rangeChanged();
    void optionsChanged();
    void waveformChanged();

private:
    void enforceRange();
    void setError(const QString &error);
    void cancelAnalysis();

    SoundFile file_;
    QMediaPlayer media_;
    QAudioOutput output_;
    QTimer transport_;
    QString error_;
    qreal rangeStart_ = 0;
    qreal rangeEnd_ = 0;
    bool loop_ = false;
    bool playWhenLoaded_ = false;
    bool analyzing_ = false;
    WaveformPtr waveform_;
    std::shared_ptr<std::atomic<bool>> cancelled_;
    SerialWorker worker_;
};
