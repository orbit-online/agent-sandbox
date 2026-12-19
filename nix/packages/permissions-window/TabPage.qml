import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ScrollView {
    id: page
    default property alias content: column.data
    contentWidth: availableWidth
    contentHeight: column.implicitHeight + 14
    clip: true

    // Our own: the style of Plasma draws a white handle on a near-white track, and that of Fusion shows only while
    // scrolling
    ScrollBar.vertical: ScrollBar {
        id: bar
        parent: page
        x: page.mirrored ? 0 : page.width - width
        y: page.topPadding
        height: page.availableHeight
        policy: size < 1 ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff
        padding: 2
        contentItem: Rectangle {
            implicitWidth: 8
            implicitHeight: 32
            radius: width / 2
            color: bar.pressed ? bar.palette.windowText : bar.palette.mid
            opacity: bar.pressed || bar.hovered ? 0.8 : 0.6
        }
        background: Item {}
    }

    ColumnLayout {
        id: column
        x: 14
        width: page.availableWidth - 28
        spacing: 14
        Item {
            implicitHeight: 0
        }
    }
}
