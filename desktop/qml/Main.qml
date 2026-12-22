import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs
import QtQuick.Layouts

ApplicationWindow {
    id: window
    width: 1120
    height: 720
    minimumWidth: 720
    minimumHeight: 480
    visible: true
    title: qsTr("WaveSearch")

    // Bare preview keys belong to the results; text fields keep their own keys.
    readonly property bool listKeys: results.activeFocus

    function focusSearch() {
        search.forceActiveFocus()
        search.selectAll()
    }

    Connections {
        target: App
        function onNotice(message) { toast.show(message) }
    }

    Shortcut { sequences: ["Ctrl+K", "Ctrl+F"]; onActivated: window.focusSearch() }
    Shortcut { sequence: "/"; enabled: window.listKeys; onActivated: window.focusSearch() }
    Shortcut { sequence: "Ctrl+Shift+O"; onActivated: folderDialog.open() }
    Shortcut { sequence: "Ctrl+Shift+C"; onActivated: App.copyForEditor() }
    Shortcut { sequence: "Ctrl+,"; onActivated: settings.open() }
    Shortcut { sequences: [StandardKey.Quit]; onActivated: Qt.quit() }
    Shortcut { sequences: ["?", "F1"]; enabled: window.listKeys; onActivated: help.open() }

    FolderDialog {
        id: folderDialog
        title: qsTr("Add a sound library")
        onAccepted: App.library.add(selectedFolder)
    }
    FileDialog {
        id: exampleDialog
        title: qsTr("Search with an audio file")
        nameFilters: [qsTr("Audio files") + " (*.wav *.w64 *.aif *.aiff *.aifc *.mp3 *.flac *.ogg *.m4a)", qsTr("All files") + " (*)"]
        onAccepted: App.results.searchByFile(selectedFile)
    }
    SettingsDialog { id: settings; anchors.centerIn: parent }
    Dialog {
        id: help
        anchors.centerIn: parent
        title: qsTr("Keyboard shortcuts")
        modal: true
        standardButtons: Dialog.Close
        GridLayout {
            columns: 2
            columnSpacing: 24
            Repeater {
                model: [
                    ["Ctrl+K  /", qsTr("Focus search")], ["↓ ↑  j k", qsTr("Next or previous sound")],
                    [qsTr("Enter"), qsTr("Play from the in point")], [qsTr("Space"), qsTr("Play or pause")],
                    ["h  l", qsTr("Skip back or forward")], ["i  o", qsTr("Set in and out points")],
                    ["x", qsTr("Clear the range")], ["f", qsTr("Add to or remove from favourites")],
                    ["b", qsTr("Show in file manager")], ["Ctrl+Shift+C", qsTr("Copy for editor")],
                    ["Ctrl+Shift+O", qsTr("Add a library")], ["Ctrl+,", qsTr("Settings")]
                ].reduce((all, pair) => all.concat(pair), [])
                Label {
                    required property string modelData
                    required property int index
                    text: modelData
                    font.bold: index % 2 === 0
                }
            }
        }
    }

    SplitView {
        anchors.fill: parent

        Sidebar {
            SplitView.preferredWidth: 230
            SplitView.minimumWidth: 160
            onAddLibrary: folderDialog.open()
            onOpenSettings: settings.open()
        }

        ColumnLayout {
            SplitView.fillWidth: true
            spacing: 0

            RowLayout {
                Layout.fillWidth: true
                Layout.margins: 12
                spacing: 8
                TextField {
                    id: search
                    Layout.fillWidth: true
                    focus: true
                    selectByMouse: true
                    placeholderText: App.results.exampleName ? qsTr("Sounds similar to %1").arg(App.results.exampleName) : qsTr("Search sounds, e.g. metal door <2s -loop")
                    Accessible.name: qsTr("Search sounds")
                    onTextEdited: App.results.query = text
                    Keys.onDownPressed: results.focusFirst()
                    Keys.onReturnPressed: results.focusFirst()
                    Keys.onEscapePressed: results.focusFirst()
                    DropArea {
                        anchors.fill: parent
                        keys: ["text/uri-list"]
                        onDropped: drop => { if (drop.hasUrls) App.results.searchByFile(drop.urls[0]) }
                    }
                }
                Button {
                    text: App.results.exampleName ? qsTr("Clear example") : qsTr("Search by file…")
                    onClicked: App.results.exampleName ? App.results.clearExample() : exampleDialog.open()
                }
            }

            ResultList {
                id: results
                Layout.fillWidth: true
                Layout.fillHeight: true
                onLeave: window.focusSearch()
            }

            PlayerPanel {
                Layout.fillWidth: true
                Layout.preferredHeight: 210
            }
        }
    }

    Rectangle {
        id: toast
        function show(message) {
            toastLabel.text = message
            opacity = 1
            hide.restart()
        }
        anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: 222 }
        width: Math.min(toastLabel.implicitWidth + 32, window.width - 40)
        height: toastLabel.implicitHeight + 18
        radius: 6
        color: palette.toolTipBase
        border.color: palette.mid
        opacity: 0
        visible: opacity > 0
        Behavior on opacity { NumberAnimation { duration: 150 } }
        Label {
            id: toastLabel
            anchors { fill: parent; margins: 9 }
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            color: palette.toolTipText
            Accessible.role: Accessible.AlertMessage
        }
        Timer { id: hide; interval: 5000; onTriggered: toast.opacity = 0 }
    }
}
