import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Card {
    id: request
    required property var modelData
    required property var view
    readonly property var cap: view.caps[modelData.capability] || {}
    readonly property bool isCommand: cap.type === "command"
    // Allowed or denied as they are: the broker refuses other values
    readonly property bool fixed: isCommand || cap.type === "port"
    readonly property var edits: view.editsOf(modelData)
    readonly property var paramTypes: fixed ? ({}) : view.types[modelData.capability] || {}
    readonly property var resolved: view.resolvedTarget(modelData.summary)

    ReadOnlyText {
        objectName: "summary-" + request.modelData.id
        Layout.fillWidth: true
        text: request.view.headline(request.modelData)
        font.bold: true
        font.pointSize: request.font.pointSize * 1.1
    }
    Badges {
        model: request.view.freeBadges(request.modelData.capability, request.modelData.id)
    }

    Repeater {
        model: request.fixed ? Object.keys(request.modelData.params || {}).sort() : []
        delegate: FieldRow {
            required property string modelData
            name: modelData
            valueName: "bound-" + request.modelData.id + "-" + modelData
            description: request.view.paramDescription(request.modelData.capability, modelData)
            value: request.view.shown(request.modelData.params[modelData])
        }
    }

    Repeater {
        model: Object.keys(request.paramTypes).sort()
        delegate: FieldRow {
            id: param
            required property string modelData
            readonly property string kind: request.paramTypes[modelData]
            name: modelData
            description: request.view.paramDescription(request.modelData.capability, modelData)
            Label {
                objectName: "opaque-" + param.modelData
                visible: param.kind === "opaque"
                readonly property var value: request.edits.params[param.modelData]
                text: value === undefined ? "not given"
                                          : "opaque, " + String(value).length + " characters, as in the summary"
                font.italic: true
                renderType: Text.NativeRendering
            }
            CheckBox {
                objectName: "param-" + param.modelData
                visible: param.kind === "boolean"
                checked: request.edits.params[param.modelData] === true
                onToggled: request.edits.params[param.modelData] = checked
                padding: 0
            }
            TextField {
                objectName: "field-" + param.modelData
                visible: param.kind !== "boolean" && param.kind !== "opaque"
                Layout.fillWidth: true
                font.family: "monospace"
                renderType: Text.NativeRendering
                text: request.edits.params[param.modelData] !== undefined
                      ? String(request.edits.params[param.modelData]) : ""
                onEditingFinished: {
                    if (text === "")
                        delete request.edits.params[param.modelData]
                    else
                        request.edits.params[param.modelData] = param.kind === "string" ? text : Number(text)
                }
            }
        }
    }
    // The path as the broker checks it, no link followed. A narrowed field asks anew
    FieldRow {
        visible: request.resolved !== null
        name: "resolves to"
        valueName: "resolved-" + request.modelData.id
        value: request.resolved ? request.resolved.path + "\n" + request.resolved.access : ""
    }

    CommandScope {
        visible: request.isCommand
        view: request.view
        key: request.modelData.id
        capability: request.modelData.capability
        heading: request.view.coversHeading(lease.currentValue || request.modelData.lease)
    }

    ColumnLayout {
        Layout.fillWidth: true
        visible: (request.modelData.command || "") !== ""
        spacing: 4
        Label {
            text: "The call asking"
            opacity: 0.7
            renderType: Text.NativeRendering
        }
        FieldRow {
            name: "command"
            valueName: "call-" + request.modelData.id
            value: request.modelData.command || ""
        }
        Repeater {
            model: Object.keys(request.modelData.arguments || {}).sort()
            delegate: FieldRow {
                required property string modelData
                name: modelData
                valueName: "argument-" + request.modelData.id + "-" + modelData
                value: request.view.shown(request.modelData.arguments[modelData])
            }
        }
    }

    Quote {
        agent: request.view.agent
        textName: "reason-" + request.modelData.id
        text: request.view.shown(request.modelData.reason)
    }

    RowLayout {
        Layout.fillWidth: true
        Layout.topMargin: 4
        ComboBox {
            id: lease
            objectName: "lease"
            textRole: "text"
            valueRole: "value"
            model: request.view.leasesFor(request.modelData)
            Component.onCompleted: currentIndex = Math.max(0, indexOfValue(request.edits.lease))
            onActivated: request.edits.lease = currentValue
        }
        Item { Layout.fillWidth: true }
        Button {
            objectName: "deny"
            text: "Deny"
            enabled: !request.view.settling
            onClicked: request.view.send({ op: "answer", pending: request.modelData.id, allow: false })
        }
        Button {
            objectName: "allow"
            text: "Allow"
            highlighted: true
            enabled: !request.view.settling
            onClicked: {
                const answer = { op: "answer", pending: request.modelData.id, allow: true,
                                 lease: lease.currentValue }
                if (!request.fixed)
                    answer.params = request.edits.params
                request.view.send(answer)
            }
        }
    }
}
