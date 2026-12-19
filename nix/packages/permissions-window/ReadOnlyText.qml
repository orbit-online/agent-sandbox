import QtQuick
import QtQuick.Controls

// Native rendering: distance fields, the default of Qt Quick, smear small text, bold most, at fractional scales
TextArea {
    readOnly: true
    selectByMouse: true
    textFormat: Text.PlainText
    wrapMode: Text.Wrap
    renderType: Text.NativeRendering
    background: null
    padding: 0
}
