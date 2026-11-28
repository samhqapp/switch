import QtQuick
import QtQuick.Effects

// App sheet (owner pick E1, the Mac's AIMAppSheet): an icon with the title (and an optional subtitle) on top,
// the message, or a big field with the message as help under it, then Cancel and the action on the right.
// A destructive action has red text. Escape cancels; Return runs the action unless it is destructive.
// Clicks outside do nothing. At most 90% of the window high; only the middle scrolls.
// Use: Theme.alert.open({ title, subtitle, provider, message, action, destructive, onAccept })
Item {
  id: root
  property var spec: ({})
  visible: false
  anchors.fill: parent
  z: 110
  readonly property bool hasField: spec.field !== undefined

  // A field alert opens with the field focused and its text selected, so typing replaces it at once.
  function open(s) {
    spec = s; visible = true
    if (field.visible) { field.input.forceActiveFocus(); field.input.selectAll() } else panel.forceActiveFocus()
  }
  function close() { visible = false }
  // spec.field (a string) adds one text field, pre-filled; onAccept then gets its text (Rename). spec.placeholder
  // shows in the empty field (default spec.fieldLabel).
  function accept() { var f = spec.onAccept; close(); if (f) f(field.text) }

  MouseArea { anchors.fill: parent; hoverEnabled: true; onWheel: function (w) { w.accepted = true }; Accessible.ignored: true }

  Item {
    id: panel
    objectName: "alert"
    width: Math.min(400, root.width - 32)
    height: Math.min(head.height + body.contentHeight + buttons.height + 20 * 2 + 16 * 2, root.height * 0.9)
    anchors.horizontalCenter: parent.horizontalCenter
    y: Math.round((parent.height - height) / 3)
    Keys.onEscapePressed: root.close()
    Keys.onReturnPressed: if (!root.spec.destructive) root.accept()
    // Tab stays inside the alert (application-modal): field, Cancel, action
    function cycle(d) {
      var l = field.visible ? [field.input, cancelBtn, acceptBtn] : [cancelBtn, acceptBtn]
      var i = -1
      for (var k = 0; k < l.length; ++k) if (l[k].activeFocus) i = k
      l[(i + d + l.length) % l.length].forceActiveFocus(Qt.TabFocusReason)
    }
    Keys.onTabPressed: cycle(1)
    Keys.onBacktabPressed: cycle(-1)
    Accessible.role: Accessible.AlertMessage
    Accessible.name: root.spec.title || ""
    Accessible.description: root.spec.message || ""

    Rectangle {
      anchors.fill: parent
      radius: 12
      color: Theme.solidSurface
      border.width: Theme.hair
      border.color: Theme.popoverBorder
      layer.enabled: true
      layer.effect: MultiEffect { shadowEnabled: true; shadowColor: "black"; shadowOpacity: Theme.dark ? 0.55 : 0.22; shadowBlur: 0.8; shadowVerticalOffset: 10 }
    }

    // Header: a 36 pt provider mark (or the app icon), the title, and the subtitle under it
    Row {
      id: head
      x: 20; y: 20
      width: parent.width - 40
      spacing: 12
      ProviderTile { visible: !!root.spec.provider; provider: root.spec.provider || "codex"; size: 36; anchors.verticalCenter: parent.verticalCenter }
      Image { visible: !root.spec.provider; source: "assets/appicon.png"; width: 36; height: 36; sourceSize: Qt.size(72, 72)
              anchors.verticalCenter: parent.verticalCenter; Accessible.ignored: true }
      Column {
        width: parent.width - 48
        anchors.verticalCenter: parent.verticalCenter
        Txt { width: parent.width; text: root.spec.title || ""; role: "heading"; wrapMode: Text.Wrap }
        Txt { width: parent.width; visible: text !== ""; text: root.spec.subtitle || ""; role: "help"; color: Theme.ink(0.72); wrapMode: Text.Wrap }
      }
    }

    // Middle: the message as body text, or the field with the message as help under it. Only this part scrolls.
    Flickable {
      id: body
      x: 20; y: head.y + head.height + 16
      width: parent.width - 40
      height: panel.height - y - buttons.height - 16 - 20
      contentHeight: mid.height
      clip: contentHeight > height
      interactive: contentHeight > height
      boundsBehavior: Flickable.StopAtBounds
      Column {
        id: mid
        width: body.width
        spacing: 8
        Txt { width: parent.width; visible: !root.hasField && text !== ""; role: "body"; text: root.spec.message || ""; wrapMode: Text.Wrap }
        FieldBox { id: field; visible: root.hasField; width: parent.width; height: 34; radius: 8
                   placeholder: root.spec.placeholder || root.spec.fieldLabel || ""
                   name: root.spec.fieldLabel || root.spec.title || ""
                   text: root.hasField ? root.spec.field : "" }
        Txt { width: parent.width; visible: root.hasField && text !== ""; role: "help"; color: Theme.ink(0.72); text: root.spec.message || ""; wrapMode: Text.Wrap }
      }
    }

    Row {
      id: buttons
      anchors.right: parent.right; anchors.rightMargin: 20
      anchors.bottom: parent.bottom; anchors.bottomMargin: 20
      spacing: 8
      PushButton { id: cancelBtn; objectName: "alert-cancel"; minWidth: 80; text: "Cancel"; onClicked: root.close() }
      PushButton {
        id: acceptBtn
        objectName: "alert-accept"
        minWidth: 80
        text: root.spec.action || "OK"
        prominent: !root.spec.destructive
        textColor: root.spec.destructive ? Theme.red : "white"
        onClicked: root.accept()
      }
    }
  }
}
