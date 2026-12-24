#pragma once

#include <QString>

namespace ws::ui {

/// Drives the real window, catalog, player and analysis with disposable data,
/// so a packaged build can be tested on the system it was built for.
class SelfCheck {
public:
    static int run(const QString& fixtures, const QString& screenshot);
};

} // namespace ws::ui
