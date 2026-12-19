import QtQuick
import QtQuick.Controls

Label {
    id: badge
    property bool warning: false
    leftPadding: 6
    rightPadding: 6
    topPadding: 1
    bottomPadding: 1
    color: warning ? "white" : palette.windowText
    font.bold: warning
    renderType: Text.NativeRendering
    background: Rectangle {
        radius: 3
        color: badge.warning ? "firebrick" : "transparent"
        border.color: badge.warning ? "firebrick" : badge.palette.mid
    }
}
