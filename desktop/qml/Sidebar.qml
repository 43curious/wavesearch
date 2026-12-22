import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Pane {
    id: sidebar
    signal addLibrary
    signal openSettings
    padding: 8

    component Entry: ItemDelegate {
        Layout.fillWidth: true
        highlighted: checked
        checkable: false
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 2

        Entry {
            text: qsTr("All sounds")
            highlighted: App.results.folderId === -1 && !App.results.favouritesOnly
            onClicked: { App.results.favouritesOnly = false; App.results.folderId = -1 }
        }
        Entry {
            text: qsTr("Favourites")
            highlighted: App.results.favouritesOnly
            onClicked: { App.results.folderId = -1; App.results.favouritesOnly = true }
        }
        RowLayout {
            Layout.topMargin: 12
            Label { Layout.fillWidth: true; Layout.leftMargin: 8; text: qsTr("Libraries"); font.bold: true }
            ToolButton { text: "+"; onClicked: sidebar.addLibrary(); Accessible.name: qsTr("Add a library"); ToolTip.text: Accessible.name; ToolTip.visible: hovered }
        }
        ListView {
            id: list
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: App.library
            activeFocusOnTab: true
            delegate: ItemDelegate {
                id: entry
                required property int folderId
                required property string name
                required property string path
                required property int count
                required property bool missing
                required property bool scanning
                width: ListView.view.width
                highlighted: App.results.folderId === folderId && !App.results.favouritesOnly
                Accessible.name: name
                Accessible.description: status.text
                contentItem: ColumnLayout {
                    spacing: 0
                    Label { Layout.fillWidth: true; color: entry.highlighted ? entry.palette.highlightedText : entry.palette.text; text: entry.name; elide: Text.ElideMiddle }
                    Label {
                        id: status
                        color: entry.highlighted ? entry.palette.highlightedText : entry.palette.text
                        Layout.fillWidth: true
                        text: entry.missing ? qsTr("Missing drive or folder") : entry.scanning ? qsTr("Scanning…") : qsTr("%n sound(s)", "", entry.count)
                        font.pixelSize: 11
                        opacity: 0.7
                        elide: Text.ElideRight
                    }
                }
                ToolTip.text: path
                ToolTip.visible: hovered
                ToolTip.delay: 700
                onClicked: { App.results.favouritesOnly = false; App.results.folderId = folderId }
                TapHandler { acceptedButtons: Qt.RightButton; onTapped: menu.popup() }
                Keys.onMenuPressed: menu.popup()
                Menu {
                    id: menu
                    MenuItem { text: qsTr("Scan again"); enabled: !entry.missing; onTriggered: App.library.rescan(entry.folderId) }
                    MenuItem {
                        text: qsTr("Remove library")
                        onTriggered: {
                            if (App.results.folderId === entry.folderId) App.results.folderId = -1
                            App.library.remove(entry.folderId)
                        }
                    }
                }
            }
        }
        Label {
            Layout.fillWidth: true
            Layout.margins: 8
            visible: text.length > 0
            text: App.library.watchProblem ? qsTr("Changes are not watched: %1").arg(App.library.watchProblem) : ""
            wrapMode: Text.Wrap
            font.pixelSize: 11
        }
        Label {
            Layout.fillWidth: true
            Layout.margins: 8
            text: App.refinementTitle
            opacity: 0.8
            font.pixelSize: 11
            elide: Text.ElideRight
            HoverHandler { id: hover }
            ToolTip.text: App.refinementDetail
            ToolTip.visible: hover.hovered
        }
        Entry { text: qsTr("Settings…"); onClicked: sidebar.openSettings() }
    }
}
