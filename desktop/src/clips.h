// Files handed to editors: the original in place, or persistent copies.
#pragma once
#include "core.h"
#include "pcm.h"

namespace clips {

struct Export {
    QString path;
    QString error;
};

// Copies the whole file unchanged, or renders [start, end) as a PCM24 WAV.
// Exports may be referenced by projects, so nothing here ever deletes them.
Export create(const SoundFile &file, qreal start, qreal end, const QString &directory, const PcmCancelled &cancelled);

} // namespace clips
