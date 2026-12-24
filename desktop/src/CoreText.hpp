#pragma once

#include "wavesearch.h"

#include <QByteArray>
#include <QDir>
#include <QString>

namespace ws::ui {

/// Copy immediately on the thread whose call failed.
inline QString lastError() {
    const char* message = ws_last_error_message();
    return message ? QString::fromUtf8(message) : QString();
}

/// A UTF-8 path with native separators, as the core stores it.
inline QByteArray nativePath(const QString& path) {
    return QDir::toNativeSeparators(path).toUtf8();
}

/// The complete indexed path, which `WSResult` can truncate. Empty when absent.
inline QString catalogPath(int fileId) {
    uint64_t required = 0;
    if (ws_file_path_v1(fileId, nullptr, 0, &required) != -2 || required < 2 || required > 64 * 1024) return {};
    QByteArray buffer(static_cast<qsizetype>(required), '\0');
    if (ws_file_path_v1(fileId, buffer.data(), required, &required) != 1) return {};
    return QString::fromUtf8(buffer.constData());
}

} // namespace ws::ui
