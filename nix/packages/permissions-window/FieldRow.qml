import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The value in a box of its own, so where a value the sandbox chose starts and ends is plain. Without value, the row
// holds what is put in it (a field to edit)
RowLayout {
    id: row
    required property string name
    property string value: ""
    // objectNames, for the tests
    property string valueName: ""
    property string nameName: ""
    property string description: ""
    property bool mono: true
    property real nameWidth: 96
    default property alias editor: slot.data
    Layout.fillWidth: true
    spacing: 10

    Label {
        objectName: row.nameName
        Layout.preferredWidth: row.nameWidth
        Layout.alignment: Qt.AlignTop
        Layout.topMargin: 3
        horizontalAlignment: Text.AlignRight
        text: row.name
        opacity: 0.7
        elide: Text.ElideRight
        renderType: Text.NativeRendering
        ToolTip.visible: row.description !== "" && hover.hovered
        ToolTip.text: row.description
        HoverHandler {
            id: hover
        }
    }
    Rectangle {
        Layout.fillWidth: true
        visible: slot.children.length === 0
        implicitHeight: valueText.implicitHeight + 6
        color: row.palette.alternateBase
        border.color: row.palette.midlight
        radius: 3
        ReadOnlyText {
            id: valueText
            objectName: row.valueName
            anchors.fill: parent
            anchors.margins: 3
            anchors.leftMargin: 6
            text: row.value
            font.family: row.mono ? "monospace" : Qt.application.font.family
        }
    }
    RowLayout {
        id: slot
        Layout.fillWidth: true
        visible: children.length > 0
    }
}
