import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ApplicationWindow {
    property string message
    width: 420
    height: 160
    visible: true
    title: "WaveSearch"
    ColumnLayout {
        anchors { fill: parent; margins: 20 }
        Label { Layout.fillWidth: true; Layout.fillHeight: true; text: message; wrapMode: Text.Wrap }
        Button { Layout.alignment: Qt.AlignRight; text: qsTr("Close"); onClicked: Qt.quit() }
    }
}
