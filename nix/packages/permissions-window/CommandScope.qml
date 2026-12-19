import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ColumnLayout {
    id: scope
    required property var view
    required property string key
    required property string capability
    property string heading: "Covers"
    readonly property var cap: view.caps[capability] || {}
    readonly property bool detailsOpen: view.isOpen("details:" + key, false)
    Layout.fillWidth: true
    spacing: 4

    Label {
        objectName: "covers-" + scope.key
        text: scope.heading
        opacity: 0.7
        renderType: Text.NativeRendering
    }
    Repeater {
        model: scope.cap.consent || []
        delegate: RowLayout {
            id: line
            required property var modelData
            required property int index
            Layout.fillWidth: true
            Layout.leftMargin: 8
            spacing: 6
            Label {
                Layout.alignment: Qt.AlignTop
                text: "•"
                renderType: Text.NativeRendering
            }
            ReadOnlyText {
                objectName: "consent-" + scope.key + "-" + line.index
                id: phrase
                // At most as wide as the phrase, wrapping when the window is narrower: a layout keeps an item that
                // doesn't fill at its preferred width, past the window. Measured apart, as the implicit width shrinks
                // once it wraps
                Layout.fillWidth: true
                Layout.maximumWidth: Math.ceil(phraseWidth.implicitWidth) + leftPadding + rightPadding
                text: line.modelData.consent
                Text {
                    id: phraseWidth
                    visible: false
                    font: phrase.font
                    text: phrase.text
                    renderType: phrase.renderType
                }
            }
            Badge {
                objectName: "consent-unrestricted-" + scope.key + "-" + line.index
                visible: line.modelData.unrestricted === true
                warning: true
                text: "unrestricted"
            }
            Label {
                objectName: "consent-commands-" + scope.key + "-" + line.index
                Layout.fillWidth: true
                // What is left after the phrase and its badge, elided before the phrase wraps
                Layout.preferredWidth: 0
                text: line.modelData.commands.join(", ")
                font.family: "monospace"
                opacity: 0.6
                elide: Text.ElideRight
                renderType: Text.NativeRendering
            }
        }
    }
    ToolButton {
        objectName: "details-toggle-" + scope.key
        Layout.leftMargin: 2
        text: (scope.detailsOpen ? "▾" : "▸") + " Details"
        onClicked: scope.view.toggle("details:" + scope.key, false)
    }
    ReadOnlyText {
        objectName: "scope-" + scope.key
        Layout.fillWidth: true
        Layout.leftMargin: 20
        visible: scope.detailsOpen
        text: scope.view.scopeText(scope.capability)
    }
}
