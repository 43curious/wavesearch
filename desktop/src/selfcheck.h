// `WaveSearch --self-check [fixtures] [--screenshot file.png]` drives the real
// application against disposable data, so CI can test the packaged builds.
#pragma once
#include <QString>

int runSelfCheck(const QString &fixtures, const QString &screenshot);
