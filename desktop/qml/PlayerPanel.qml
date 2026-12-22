import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import WaveSearch

Pane {
    id: panel
    readonly property var player: App.player
    property real progress: 0
    padding: 12

    function clock(fraction) {
        const seconds = fraction * player.duration / 1000
        const minutes = Math.floor(seconds / 60)
        return minutes + ":" + (seconds - minutes * 60).toFixed(2).padStart(5, "0")
    }

    FrameAnimation { running: panel.player.playing; onTriggered: panel.progress = panel.player.progress() }
    Connections {
        target: panel.player
        function onPlayingChanged() { panel.progress = panel.player.progress() }
        function onFileChanged() { panel.progress = 0 }
        function onWaveformChanged() { wave.showWaveformOf(panel.player) }
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 8

        RowLayout {
            Layout.fillWidth: true
            Label {
                Layout.fillWidth: true
                text: panel.player.name || qsTr("Select a sound to preview it")
                font.bold: true
                elide: Text.ElideMiddle
                textFormat: Text.PlainText
            }
            Label { text: panel.player.loudness; opacity: 0.7 }
            Label { visible: panel.player.fileId !== 0; text: panel.clock(panel.progress) + " / " + panel.clock(1) }
        }

        Rectangle {
            id: canvas
            Layout.fillWidth: true
            Layout.fillHeight: true
            color: palette.base
            border.color: palette.mid
            radius: 4
            clip: true
            Accessible.role: Accessible.Slider
            Accessible.name: qsTr("Playback position")
            Accessible.onIncreaseAction: panel.player.nudge(500)
            Accessible.onDecreaseAction: panel.player.nudge(-500)

            Rectangle {
                visible: panel.player.hasRange
                x: panel.player.rangeStart * parent.width
                width: (panel.player.rangeEnd - panel.player.rangeStart) * parent.width
                height: parent.height
                color: palette.highlight
                opacity: 0.25
            }
            WaveformItem {
                id: wave
                anchors { fill: parent; margins: 1 }
                color: palette.placeholderText
                playedColor: palette.highlight
                progress: panel.progress
            }
            Rectangle { visible: panel.player.fileId !== 0; x: panel.progress * parent.width; width: 1; height: parent.height; color: palette.text }
            Label {
                anchors.centerIn: parent
                width: parent.width - 40
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                text: panel.player.error
            }
            BusyIndicator { anchors { right: parent.right; top: parent.top; margins: 4 } implicitWidth: 20; implicitHeight: 20; running: panel.player.analyzing }

            MouseArea {
                anchors.fill: parent
                enabled: panel.player.fileId !== 0
                property real pressedAt: 0
                property bool exporting: false
                property bool dragged: false
                onPressed: mouse => {
                    pressedAt = mouse.x / width
                    dragged = false
                    // A drag that starts inside the selection carries it to the editor.
                    exporting = panel.player.hasRange && pressedAt >= panel.player.rangeStart && pressedAt <= panel.player.rangeEnd
                }
                onPositionChanged: mouse => {
                    if (!dragged && Math.abs(mouse.x - pressedAt * width) < 5) return
                    if (exporting) { if (!dragged) App.beginRangeDrag() }
                    else panel.player.setRange(pressedAt, mouse.x / width)
                    dragged = true
                }
                onReleased: {
                    if (dragged) return
                    if (panel.player.hasRange && !exporting) panel.player.clearRange()
                    panel.player.seek(pressedAt)
                    panel.progress = pressedAt
                }
            }
        }

        // Wraps in narrow windows and longer languages.
        Flow {
            objectName: "playerControls"
            Layout.fillWidth: true
            spacing: 8
            enabled: panel.player.fileId !== 0

            component Caption: Label { height: rate.height; verticalAlignment: Text.AlignVCenter }

            Button { text: panel.player.playing ? qsTr("Pause") : qsTr("Play"); onClicked: panel.player.togglePlay() }
            CheckBox { height: rate.height; text: qsTr("Loop"); checked: panel.player.loop; onToggled: panel.player.loop = checked }
            Row {
                spacing: 6
                Caption { text: qsTr("Rate") }
                ComboBox {
                    id: rate
                    readonly property var rates: [0.5, 0.75, 1, 1.25, 1.5, 2]
                    width: 80
                    model: rates.map(r => r + "×")
                    currentIndex: 2
                    Accessible.name: qsTr("Playback rate")
                    onActivated: panel.player.rate = rates[currentIndex]
                }
            }
            CheckBox { height: rate.height; text: qsTr("Keep pitch"); checked: panel.player.keepPitch; onToggled: panel.player.keepPitch = checked }
            Row {
                spacing: 6
                Caption { text: qsTr("Volume") }
                Slider { width: 90; height: rate.height; value: panel.player.volume; onMoved: panel.player.volume = value; Accessible.name: qsTr("Volume") }
            }
            Row {
                visible: panel.player.hasRange
                spacing: 6
                Caption { text: panel.clock(panel.player.rangeStart) + " – " + panel.clock(panel.player.rangeEnd) }
                Button { text: qsTr("Clear range"); onClicked: panel.player.clearRange() }
            }
            Button { text: App.exporting ? qsTr("Preparing…") : qsTr("Copy for editor"); enabled: !App.exporting; onClicked: App.copyForEditor() }
        }
    }
}
