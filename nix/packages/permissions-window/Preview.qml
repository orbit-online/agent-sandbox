import QtQuick
import QtQuick.Controls

ApplicationWindow {
    id: win
    width: Number(arg("--width", "640"))
    height: Number(arg("--height", "720"))
    visible: true
    title: "Claude permissions"

    function arg(name, fallback) {
        const args = Qt.application.arguments
        const i = args.indexOf(name)
        return i >= 0 && i + 1 < args.length ? args[i + 1] : fallback
    }

    QtObject {
        id: mock
        property string state: ""
        property string error: ""
        property string command: ""
        onCommandChanged: {
            if (command === "")
                return
            console.log("command:", command)
            const c = JSON.parse(command)
            const st = JSON.parse(state)
            if (c.op === "answer")
                st.pending = st.pending.filter(p => p.id !== c.pending)
            if (c.op === "revoke")
                st.grants = st.grants.filter(g => g.id !== c.grant)
            state = JSON.stringify(st)
        }
        Component.onCompleted: {
            const xhr = new XMLHttpRequest()
            xhr.open("GET", Qt.resolvedUrl("file://" + win.arg("--state", "")), false)
            xhr.send()
            // 42 minutes left, whenever the preview runs
            const st = JSON.parse(xhr.responseText)
            for (const g of st.grants || [])
                if (g.expires)
                    g.expires = new Date(Date.now() + 42 * 60000).toISOString()
            state = JSON.stringify(st)
        }
    }

    Rectangle {
        id: content
        anchors.fill: parent
        color: win.palette.window
        Permissions {
            id: view
            anchors.fill: parent
            broker: mock
            // Allow and Deny enabled at once, for a screenshot
            settleMs: 0
            expanded: {
                const e = {}
                for (const k of win.arg("--expand", "").split(",").filter(k => k))
                    e[k] = true
                return e
            }
        }
    }

    // After the requests arrived, which bring their tab to the front
    Timer {
        interval: 100
        running: win.arg("--page", "") !== ""
        onTriggered: view.page = win.arg("--page", "")
    }

    Timer {
        interval: 500
        running: win.arg("--screenshot", "") !== ""
        onTriggered: content.grabToImage(r => {
            r.saveToFile(win.arg("--screenshot", ""))
            Qt.quit()
        })
    }
}
