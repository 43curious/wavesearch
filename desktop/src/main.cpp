#include "MainWindow.hpp"

#include <QApplication>
#include <QPalette>

int main(int argc, char* argv[]) {
    QApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("WaveSearch"));
    app.setApplicationVersion(QStringLiteral("0.0.1"));
    app.setOrganizationName(QStringLiteral("WaveSearch"));

    // Match the macOS default Rose accent (#ed5487).
    QPalette pal = app.palette();
    const QColor rose(0xed, 0x54, 0x87);
    pal.setColor(QPalette::Highlight, rose);
    pal.setColor(QPalette::Link, rose);
    app.setPalette(pal);

    ws::ui::MainWindow window;
    window.show();
    return app.exec();
}
