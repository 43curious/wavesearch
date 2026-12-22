import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs
import QtQuick.Layouts

Dialog {
    id: root
    title: qsTr("Settings")
    modal: true
    width: 520
    standardButtons: Dialog.Close

    component Section: Label { font.bold: true; Layout.topMargin: 10 }
    component Hint: Label { Layout.fillWidth: true; wrapMode: Text.Wrap; opacity: 0.7; font.pixelSize: 11 }

    FileDialog {
        id: file
        property var action
        function ask(title, mode, suffix, filter, then) {
            file.title = title
            file.fileMode = mode
            file.defaultSuffix = suffix
            file.nameFilters = [filter]
            action = then
            open()
        }
        onAccepted: action(selectedFile)
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 6

        Section { text: qsTr("Editor imports") }
        RadioButton { text: qsTr("Keep the files in place"); checked: !App.copyToExports; onClicked: App.copyToExports = false }
        RadioButton { text: qsTr("Copy files to Exports"); checked: App.copyToExports; onClicked: App.copyToExports = true }
        Hint { text: qsTr("In place, editors receive the complete original even for a range. Copies are kept in Exports because your projects may use them.") }
        Button { text: qsTr("Open Exports"); onClicked: App.openExports() }

        Section { text: qsTr("Preview") }
        CheckBox { text: qsTr("Autoplay selected sounds"); checked: App.autoplay; onToggled: App.autoplay = checked }

        Section { text: qsTr("Background analysis") }
        ComboBox {
            Layout.preferredWidth: 220
            model: [qsTr("Fast only"), qsTr("Balanced"), qsTr("Complete")]
            currentIndex: App.refinementMode
            onActivated: App.refinementMode = currentIndex
            Accessible.name: qsTr("Background analysis")
        }
        Hint { text: qsTr("Balanced works while the computer is idle and on mains power. Complete works whenever you are not searching or playing.") + "\n" + App.refinementDetail }

        Section { text: qsTr("Catalog") }
        Flow {
            Layout.fillWidth: true
            spacing: 6
            Button {
                text: qsTr("Back up catalog…")
                onClicked: file.ask(text, FileDialog.SaveFile, "sqlite", qsTr("Catalog backup") + " (*.sqlite)", url => App.backUp(url))
            }
            Button {
                text: qsTr("Export favourites and tags…")
                onClicked: file.ask(text, FileDialog.SaveFile, "json", "JSON (*.json)", url => App.exportSelects(url))
            }
            Button {
                text: qsTr("Import favourites and tags…")
                onClicked: file.ask(text, FileDialog.OpenFile, "", "JSON (*.json)", url => App.importSelects(url))
            }
        }
        Hint { Layout.topMargin: 10; text: qsTr("WaveSearch %1").arg(App.version) }
    }
}
