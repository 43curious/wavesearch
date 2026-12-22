import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

FocusScope {
    id: root
    signal leave

    function focusFirst() {
        list.forceActiveFocus()
        if (list.currentIndex < 0 && list.count > 0) list.currentIndex = 0
    }
    function duration(ms) {
        if (ms <= 0) return "–"
        const seconds = ms / 1000
        const minutes = Math.floor(seconds / 60)
        return minutes + ":" + (seconds - minutes * 60).toFixed(1).padStart(4, "0")
    }

    Dialog {
        id: tagDialog
        property int row: -1
        anchors.centerIn: parent
        title: qsTr("Add a tag")
        modal: true
        standardButtons: Dialog.Ok | Dialog.Cancel
        onOpened: { tag.clear(); tag.forceActiveFocus() }
        onAccepted: App.results.addTag(row, tag.text)
        TextField { id: tag; width: 240; maximumLength: 64; Accessible.name: qsTr("Tag name"); onAccepted: tagDialog.accept() }
    }

    Menu {
        id: menu
        property int row: -1
        MenuItem { text: qsTr("Find similar sounds"); onTriggered: App.results.findSimilar(menu.row) }
        MenuItem { text: qsTr("Add to or remove from favourites"); onTriggered: App.results.toggleFavourite(menu.row) }
        MenuItem { text: qsTr("Add a tag…"); onTriggered: { tagDialog.row = menu.row; tagDialog.open() } }
        MenuSeparator {}
        MenuItem { text: qsTr("Copy for editor"); onTriggered: App.copyForEditor() }
        MenuItem { text: qsTr("Show in file manager"); onTriggered: App.reveal() }
    }

    ListView {
        id: list
        anchors.fill: parent
        focus: true
        clip: true
        model: App.results
        currentIndex: -1
        highlightMoveDuration: 0
        reuseItems: true
        acceptedButtons: Qt.NoButton // Pointer drags carry files; the wheel scrolls.
        activeFocusOnTab: true
        Accessible.role: Accessible.List
        Accessible.name: qsTr("Results")
        ScrollBar.vertical: ScrollBar {}

        property int selectedId: 0
        onCurrentIndexChanged: if (currentIndex >= 0) App.select(currentIndex)
        Connections {
            target: App.player
            function onFileChanged() { if (App.player.fileId) list.selectedId = App.player.fileId }
        }
        Connections {
            target: App.results
            // Background rescans refill the list; keep the same sound selected.
            function onLoaded() {
                const row = App.results.rowOf(list.selectedId)
                if (row !== list.currentIndex) list.currentIndex = row
            }
        }

        Keys.onPressed: event => {
            const moves = { [Qt.Key_J]: 1, [Qt.Key_K]: -1 }
            if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
            event.accepted = true
            if (event.key in moves) list.currentIndex = Math.max(0, Math.min(list.count - 1, list.currentIndex + moves[event.key]))
            else if (event.key === Qt.Key_Home) list.currentIndex = 0
            else if (event.key === Qt.Key_End || (event.key === Qt.Key_G && event.modifiers & Qt.ShiftModifier)) list.currentIndex = list.count - 1
            else if (event.key === Qt.Key_Space) App.player.togglePlay()
            else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) App.player.playFromStart()
            else if (event.key === Qt.Key_H) App.player.nudge(-500)
            else if (event.key === Qt.Key_L) App.player.nudge(500)
            else if (event.key === Qt.Key_I) App.player.markIn()
            else if (event.key === Qt.Key_O) App.player.markOut()
            else if (event.key === Qt.Key_X) App.player.clearRange()
            else if (event.key === Qt.Key_F) App.results.toggleFavourite(list.currentIndex)
            else if (event.key === Qt.Key_B) App.reveal()
            else if (event.key === Qt.Key_Escape) root.leave()
            else event.accepted = false
        }

        delegate: ItemDelegate {
            id: row
            required property int index
            required property int fileId
            required property string name
            required property string folderPath
            required property int durationMs
            required property bool favourite
            width: ListView.view.width
            height: 44
            highlighted: ListView.isCurrentItem
            focusPolicy: Qt.NoFocus
            Accessible.name: name
            Accessible.description: folderPath + ", " + root.duration(durationMs) + (favourite ? ", " + qsTr("Favourite") : "")
            onPressed: { list.currentIndex = index; list.forceActiveFocus() }
            onDoubleClicked: App.player.playFromStart()
            readonly property color ink: highlighted ? palette.highlightedText : palette.text
            contentItem: RowLayout {
                spacing: 12
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0
                    Label { Layout.fillWidth: true; color: row.ink; text: row.name; elide: Text.ElideMiddle; textFormat: Text.PlainText }
                    Label { Layout.fillWidth: true; color: row.ink; text: row.folderPath; elide: Text.ElideLeft; opacity: 0.6; font.pixelSize: 11; textFormat: Text.PlainText }
                }
                Label { color: row.ink; text: "★"; visible: row.favourite }
                Label { color: row.ink; text: root.duration(row.durationMs); Layout.preferredWidth: 60; horizontalAlignment: Text.AlignRight }
            }
            DragHandler {
                target: null
                acceptedButtons: Qt.LeftButton
                onActiveChanged: if (active) App.beginDrag(row.index)
            }
            TapHandler {
                acceptedButtons: Qt.RightButton
                onTapped: { list.currentIndex = row.index; menu.row = row.index; menu.popup() }
            }
        }

        Label {
            anchors.centerIn: parent
            width: parent.width - 80
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            visible: list.count === 0 && !App.results.searching
            opacity: 0.7
            text: App.results.error ? qsTr("Search failed: %1").arg(App.results.error)
                : App.library.rowCount() === 0 ? qsTr("Add a folder of sounds to start searching")
                : qsTr("No sounds match")
        }
    }
}
