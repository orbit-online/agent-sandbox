import QtQuick
import QtQuick.Layouts

Flow {
    id: badges
    required property var model
    Layout.fillWidth: true
    // As wide as the card gives, never wider
    Layout.preferredWidth: 0
    visible: model.length > 0
    spacing: 4
    Repeater {
        model: badges.model
        delegate: Badge {
            required property var modelData
            objectName: modelData.name
            text: modelData.text
            warning: modelData.warning === true
        }
    }
}
