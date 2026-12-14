import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Background Jobs: your own systemd jobs in the bar.
//
// The bar icon is quiet while your jobs are fine and turns urgent, with a
// count, when one has failed. Clicking it opens a panel with your jobs in
// groups (one-off systemd-run jobs, services, timers, system units); clicking
// a job shows what it is for (its description and your own note), its status,
// resources, recent logs and unit file, with buttons to start, stop, restart,
// run a timer now, start it at login, follow its logs or open its unit file.
//
// bin/background-jobs does the systemd side and decides which jobs are yours;
// this file only draws what it returns and runs it with fixed arguments.
Panel {
  id: root
  moduleName: "herremig.background-jobs"
  ipcTarget: "herremig.background-jobs"
  manageIpc: false

  readonly property string cli: Qt.resolvedUrl("bin/background-jobs").toString().replace(/^file:\/\//, "")
  readonly property bool notifyOnFailure: setting("notifyOnFailure", true) !== false
  readonly property int checkIntervalSec: Math.max(15, Math.min(900, Number(setting("checkIntervalSec", 60)) || 60))

  // ---- list state
  property var groups: []
  property var others: []
  property int failedCount: 0
  property int runningCount: 0
  property bool loaded: false
  property bool loadFailed: false
  property bool showAll: false
  readonly property var rows: Model.flatten(groups, showAll ? others : [])
  readonly property int jobTotal: {
    var n = 0
    for (var i = 0; i < groups.length; i++) n += groups[i].jobs.length
    return n
  }
  property int cursor: 0
  property bool cursorActive: false
  property real now: Date.now() / 1000

  // ---- details state: "" shows the list
  property string detailsKey: ""
  property var details: null
  readonly property var current: details && details.key === detailsKey ? details : findJob(detailsKey)
  property bool showUnitFile: false

  // ---- feedback
  property string message: ""
  property bool messageIsError: false

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color accent: Commons.Color.accent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // Content items, null until the panel first opens.
  readonly property Item flick: panel.loadedContent ? panel.loadedContent.flick : null
  readonly property Item rowsRepeater: panel.loadedContent ? panel.loadedContent.rowsRepeater : null
  readonly property Item noteField: panel.loadedContent ? panel.loadedContent.noteField : null

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---------------------------------------------------------------- text

  function fmt(n, decimals) { return Commons.I18n.formatNumber(n, decimals || 0) }
  function span(seconds) { return Model.spanText(seconds, strings.tn, root.fmt) }
  function stateText(state) { return state ? strings.t("state." + state) : "" }
  function timingText(job) {
    var t = Model.timing(job, root.now)
    return t ? strings.t(t[0]).arg(root.span(t[1])) : ""
  }
  function toneColor(state) {
    var tone = Model.tone(state)
    if (tone === "failed") return root.urgent
    if (tone === "running" || tone === "busy") return root.accent
    if (tone === "waiting") return Qt.alpha(root.foreground, 0.7)
    return "transparent"
  }
  // The row's second line: badges, then your note, or else the description.
  function subline(job) {
    var parts = []
    if (job.scope === "system") parts.push(strings.t("badge.system"))
    if (job.kind === "transient") parts.push(strings.t("badge.oneOff"))
    if (job.pinned) parts.push(strings.t("badge.pinned"))
    if (job.hidden) parts.push(strings.t("badge.hidden"))
    var text = job.note !== "" ? job.note : job.description
    if (text !== "") parts.push(text)
    return parts.join(" · ")
  }
  function ago(epoch) { return epoch > 0 ? strings.t("info.ago").arg(root.span(root.now - epoch)) : strings.t("info.never") }

  // Label/value pairs for the details view, leaving out what doesn't apply.
  function infoRows(d) {
    if (!d) return []
    var rows = []
    var add = function(key, value) { if (value !== undefined && value !== null && String(value) !== "") rows.push({ label: strings.t(key), value: String(value) }) }
    var status = root.stateText(d.state)
    if (d.failed && d.result && d.result !== "success") status += " · " + d.result
    add("info.status", status)
    if (d.kind === "timer") {
      add("info.nextRun", d.nextRun > root.now ? strings.t("info.in").arg(root.span(d.nextRun - root.now))
        : (d.state === "scheduled" ? strings.t("info.notScheduled") : strings.t("info.never")))
      add("info.lastRun", d.lastRun > 0 ? root.ago(d.lastRun) : strings.t("info.notSinceBoot"))
      add("info.starts", d.service)
    } else if (d.started > 0 && (d.runState === "running" || d.runState === "done")) {
      add("info.since", root.ago(d.started))
    }
    if (d.pid > 0) add("info.pid", d.pid)
    if (d.exitStatus >= 0 && d.runState !== "running" && (d.started > 0 || d.stopped > 0))
      add("info.lastExit", d.exitStatus === 0 && d.result === "success" ? strings.t("info.exitOk") : strings.t("info.exitCode").arg(d.exitStatus))
    if (d.restarts > 0) add("info.restarts", root.fmt(d.restarts))
    if (d.memory >= 0) add("info.memory", Model.bytes(d.memory, root.fmt))
    if (d.vram > 0) add("info.vram", Model.bytes(d.vram, root.fmt))
    if (d.cpuNs >= 0) add("info.cpu", d.cpuNs < 60e9 ? root.fmt(d.cpuNs / 1e9, 1) + " s" : root.span(d.cpuNs / 1e9))
    if (d.tasks > 0) add("info.tasks", root.fmt(d.tasks))
    add("info.runAs", d.runAs)
    add("info.command", d.command)
    add("info.file", d.fragment)
    add("info.dropIns", d.dropIns)
    add("info.docs", d.documentation)
    return rows
  }

  // ---------------------------------------------------------------- data

  function findJob(key) {
    if (!key) return null
    var lists = [root.others]
    for (var i = 0; i < root.groups.length; i++) lists.push(root.groups[i].jobs)
    for (var l = 0; l < lists.length; l++)
      for (var j = 0; j < lists[l].length; j++) if (lists[l][j].key === key) return lists[l][j]
    return null
  }

  function refresh() {
    if (listProc.running) return
    listProc.command = [root.cli, "list"].concat(root.notifyOnFailure ? ["--notify"] : [])
    listProc.running = true
  }

  function fetchDetails() {
    var job = root.findJob(root.detailsKey) || root.details
    if (!job || detailsProc.running) return
    detailsProc.key = job.key
    detailsProc.command = [root.cli, "details", job.scope, job.unit]
    detailsProc.running = true
  }

  function openDetails(job) {
    if (!job) return
    root.detailsKey = job.key
    root.details = null
    root.showUnitFile = false
    root.say("", false)
    if (root.flick) root.flick.contentY = 0
    root.fetchDetails()
  }

  function back() {
    root.detailsKey = ""
    root.details = null
    root.say("", false)
    root.scrollToCursor()
  }

  function say(text, isError) {
    root.message = text
    root.messageIsError = isError
    if (text !== "" && !isError) messageTimer.restart()
  }

  // start | stop | restart | run | enable | disable, through systemctl.
  function act(job, verb) {
    if (!job || actionProc.running) return
    actionProc.verb = verb
    actionProc.scope = job.scope
    actionProc.command = [root.cli, "action", job.scope, job.unit, verb]
    root.say(strings.t("busy." + verb), false)
    actionProc.running = true
  }

  // pin | unpin | hide | unhide | note
  function edit(job, op, text) {
    if (!job) return
    if (configProc.running) { configProc.queue.push([job, op, text]); return }
    configProc.op = op
    configProc.command = [root.cli, op, job.scope, job.unit].concat(op === "note" ? [String(text || "")] : [])
    configProc.running = true
  }

  function togglePin(job) { if (job) root.edit(job, job.pinned ? "unpin" : "pin") }
  function toggleHide(job) {
    if (!job) return
    root.edit(job, job.hidden ? "unhide" : "hide")
    if (!job.hidden && root.detailsKey === job.key) root.back()
  }
  function startStop(job) { if (job) root.act(job, Model.isActive(job.state) ? "stop" : "start") }
  function enabledOn(job) { return !!job && (job.enabled === "enabled" || job.enabled === "enabled-runtime" || job.enabled === "linked") }

  function followLogs(job) {
    var d = root.details && job && root.details.key === job.key ? root.details : null
    if (!job) return
    var unit = d && d.runUnit ? d.runUnit : (job.kind === "timer" && job.service ? job.service : job.unit)
    Quickshell.execDetached(["omarchy-launch-tui", "--title=" + job.name,
      "journalctl", job.scope === "user" ? "--user-unit=" + unit : "--unit=" + unit, "-f", "-n", "200"])
    root.close()
  }

  function openUnitFile(job) {
    var d = root.details && job && root.details.key === job.key ? root.details : null
    if (!d || d.fragment === "") return
    Quickshell.execDetached(["omarchy-launch-editor", d.fragment])
    root.close()
  }

  // ---------------------------------------------------------------- cursor

  function moveCursor(dy) {
    var count = Model.jobCount(root.rows)
    if (count === 0) return
    if (!root.cursorActive) { root.cursorActive = true; root.cursor = Math.max(0, Math.min(root.cursor, count - 1)) }
    else root.cursor = Math.max(0, Math.min(count - 1, root.cursor + dy))
    root.scrollToCursor()
  }

  function scrollToCursor() {
    if (!root.flick || !root.rowsRepeater) return
    Qt.callLater(function() {
      if (!root.flick || !root.rowsRepeater || root.detailsKey !== "") return
      for (var i = 0; i < root.rowsRepeater.count; i++) {
        var item = root.rowsRepeater.itemAt(i)
        if (!item || item.jobIndex !== root.cursor) continue
        var top = item.mapToItem(root.flick.contentItem, 0, 0).y
        var bottom = top + item.height
        var margin = Style.space(8)
        var maxY = Math.max(0, root.flick.contentHeight - root.flick.height)
        if (top < root.flick.contentY + margin) root.flick.contentY = Math.max(0, top - margin)
        else if (bottom > root.flick.contentY + root.flick.height - margin) root.flick.contentY = Math.min(maxY, bottom + margin - root.flick.height)
        return
      }
    })
  }

  function scrollBy(dy) {
    if (!root.flick) return
    var maxY = Math.max(0, root.flick.contentHeight - root.flick.height)
    root.flick.contentY = Math.max(0, Math.min(maxY, root.flick.contentY + dy * Style.space(60)))
  }

  function cursorJob() { return root.cursorActive ? Model.jobAt(root.rows, root.cursor) : null }

  function onKey(t) {
    var job = root.detailsKey !== "" ? root.current : root.cursorJob()
    if (root.detailsKey === "") {
      if (t === "r") root.refresh()
      else if (t === "a") root.showAll = !root.showAll
      else if (t === "p") root.togglePin(job)
      return
    }
    if (t === "s") root.startStop(job)
    else if (t === "r" && job && job.kind !== "timer") root.act(job, "restart")
    else if (t === "t" && job && job.kind === "timer") root.act(job, "run")
    else if (t === "l") root.followLogs(job)
    else if (t === "u") root.openUnitFile(job)
    else if (t === "p") root.togglePin(job)
    else if (t === "i" && root.noteField) root.noteField.forceActiveFocus()
  }

  onOpenedChanged: {
    if (opened) {
      root.now = Date.now() / 1000
      root.cursorActive = false
      root.refresh()
      if (root.detailsKey !== "") root.fetchDetails()
      Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
    } else {
      // Each visit starts from the list.
      root.detailsKey = ""
      root.details = null
      root.message = ""
    }
  }
  onShowAllChanged: {
    var count = Model.jobCount(root.rows)
    if (root.cursor >= count) root.cursor = Math.max(0, count - 1)
  }

  // ---------------------------------------------------------------- processes

  // Fast while the panel is open; otherwise slow, to catch failures for the
  // bar icon and the notification.
  Timer {
    interval: root.opened ? 4000 : root.checkIntervalSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    interval: 3000
    running: root.opened && root.detailsKey !== ""
    repeat: true
    onTriggered: root.fetchDetails()
  }

  Timer {
    interval: 1000
    running: root.opened
    repeat: true
    onTriggered: root.now = Date.now() / 1000
  }

  Timer {
    id: messageTimer
    interval: 3500
    onTriggered: if (!root.messageIsError) root.message = ""
  }

  Process {
    id: listProc
    stdout: StdioCollector { id: listOut; waitForEnd: true }
    onExited: function(exitCode) {
      var data = exitCode === 0 ? Model.parseList(listOut.text) : null
      root.loadFailed = data === null
      root.loaded = true
      if (!data) return
      root.groups = data.groups
      root.others = data.others
      root.failedCount = data.failedCount
      root.runningCount = data.runningCount
      root.now = Date.now() / 1000
      var count = Model.jobCount(root.rows)
      if (root.cursor >= count) root.cursor = Math.max(0, count - 1)
    }
  }

  Process {
    id: detailsProc
    property string key: ""
    stdout: StdioCollector { id: detailsOut; waitForEnd: true }
    onExited: function(exitCode) {
      if (key !== root.detailsKey) return
      var d = exitCode === 0 ? Model.parseDetails(detailsOut.text) : null
      if (d) root.details = d
    }
  }

  Process {
    id: actionProc
    property string verb: ""
    property string scope: ""
    stdout: StdioCollector { id: actionOut; waitForEnd: true }
    onExited: function(exitCode) {
      var error = ""
      if (exitCode !== 0) {
        try { error = Model.clip(JSON.parse(actionOut.text).error, 200) } catch (err) { error = "" }
        root.say(strings.t("failed").arg(error || ("exit " + exitCode)), true)
      } else {
        root.say(strings.t("done." + verb), false)
      }
      root.refresh()
      root.fetchDetails()
    }
  }

  Process {
    id: configProc
    property string op: ""
    property var queue: []
    stdout: StdioCollector { id: configOut; waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        var error = ""
        try { error = Model.clip(JSON.parse(configOut.text).error, 200) } catch (err) { error = "" }
        root.say(strings.t("failed").arg(error || ("exit " + exitCode)), true)
      } else if (op === "note") {
        root.say(strings.t("noteSaved"), false)
      } else {
        root.say(strings.t("done." + op), false)
      }
      root.refresh()
      if (root.detailsKey !== "") root.fetchDetails()
      if (queue.length > 0) {
        var next = queue.shift()
        root.edit(next[0], next[1], next[2])
      }
    }
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { root.refresh(); return "ok" }
    // Open a job's details: `omarchy-shell herremig.background-jobs details user:foo.service`.
    function details(key: string): string {
      var job = root.findJob(key)
      if (!job) return "no such job"
      root.open()
      root.openDetails(job)
      return "ok"
    }
    function failed(): int { return root.failedCount }
  }

  // ---------------------------------------------------------------- bar icon

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    // md-cog_play; md-cog_stop while something failed.
    text: root.failedCount > 0 ? "\u{F1937}" : "\u{F1935}"
    active: root.failedCount > 0
    labelText: root.failedCount > 0 ? root.fmt(root.failedCount) : ""
    tooltipText: root.opened ? "" : (root.failedCount > 0
      ? strings.tn("tooltip.failed", root.failedCount).arg(root.fmt(root.failedCount))
      : strings.tn("tooltip.ok", root.runningCount).arg(root.fmt(root.runningCount)))
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) root.refresh()
      else root.toggle()
    }
  }

  // ---------------------------------------------------------------- panel

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    // A system job asks for your password through polkit: let its prompt
    // have the keyboard while the panel waits.
    yielding: actionProc.running && actionProc.scope === "system"
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(460))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(640))

    content: PanelKeyCatcher {
      id: keys
      property alias flick: flick
      property alias rowsRepeater: rowsRepeater
      property alias noteField: noteField
      implicitHeight: column.implicitHeight
      anchors.fill: parent
      blocked: noteField.activeFocus

      onMoveRequested: function(dx, dy) {
        if (root.detailsKey !== "") {
          if (dx === -1) root.back()
          else root.scrollBy(dy)
          return
        }
        if (dy !== 0) root.moveCursor(dy)
        else if (dx === 1) root.openDetails(root.cursorJob())
      }
      onActivateRequested: if (root.detailsKey === "") root.openDetails(root.cursorJob())
      onCloseRequested: root.detailsKey !== "" ? root.back() : root.close()
      onDeleteRequested: root.toggleHide(root.detailsKey !== "" ? root.current : root.cursorJob())
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t, modifiers) { root.onKey(String(t).toLowerCase()) }

      Flickable {
        id: flick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: flick.width
          spacing: Style.space(10)

          // ------------------------------------------------ list view

          PanelHero {
            visible: root.detailsKey === ""
            width: parent.width
            title: strings.t("title")
            meta: !root.loaded ? strings.t("summary.loading")
              : (root.failedCount > 0 ? strings.tn("summary.failed", root.failedCount).arg(root.fmt(root.failedCount))
              : (root.jobTotal === 0 ? strings.t("summary.none")
              : strings.tn("summary.counts", root.jobTotal).arg(root.fmt(root.jobTotal)).arg(root.fmt(root.runningCount))))
            foreground: root.foreground
            fontFamily: root.fontFamily
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: root.failedCount > 0 ? "\u{F1937}" : "\u{F1935}"
                color: root.failedCount > 0 ? root.urgent : root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Message { visible: root.message !== "" }

          PlainText {
            visible: root.detailsKey === "" && root.loaded && root.loadFailed
            width: parent.width
            text: strings.t("loadError")
            color: root.urgent
            wrapMode: Text.WordWrap
          }

          Column {
            visible: root.detailsKey === ""
            width: parent.width
            spacing: Style.space(4)

            Repeater {
              id: rowsRepeater
              model: root.rows
              delegate: Item {
                id: rowItem
                required property var modelData
                readonly property int jobIndex: modelData.header ? -1 : modelData.jobIndex
                width: column.width
                implicitHeight: modelData.header ? headerText.implicitHeight + Style.space(10) : jobRow.implicitHeight

                PanelSectionHeader {
                  id: headerText
                  visible: rowItem.modelData.header
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.bottom: parent.bottom
                  anchors.bottomMargin: Style.space(2)
                  text: rowItem.modelData.header ? strings.t("group." + rowItem.modelData.group) : ""
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                }

                JobRow {
                  id: jobRow
                  visible: !rowItem.modelData.header
                  width: parent.width
                  job: rowItem.modelData.header ? null : rowItem.modelData.job
                  rowIndex: rowItem.jobIndex
                }
              }
            }
          }

          Button {
            visible: root.detailsKey === "" && root.loaded && !root.loadFailed
            text: root.showAll ? strings.t("showMine") : strings.t("showAll")
            tooltipText: root.showAll ? "" : strings.t("showAllHint")
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            onClicked: root.showAll = !root.showAll
          }

          PlainText {
            visible: root.detailsKey === ""
            width: parent.width
            text: strings.t("hints.list")
            color: root.dim
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }

          // ------------------------------------------------ details view

          RowLayout {
            visible: root.detailsKey !== ""
            width: parent.width
            spacing: Style.space(8)

            PanelActionButton {
              iconText: Commons.I18n.rightToLeft ? "\u{F0142}" : "\u{F0141}"
              tooltipText: strings.t("back")
              foreground: root.foreground
              fontFamily: root.fontFamily
              Layout.alignment: Qt.AlignTop
              onClicked: root.back()
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(2)

              PlainText {
                Layout.fillWidth: true
                text: root.current ? root.current.name : ""
                font.pixelSize: Style.font.subtitle
                font.bold: true
                elide: Text.ElideRight
              }
              PlainText {
                Layout.fillWidth: true
                visible: text !== ""
                text: root.current ? [root.current.scope === "system" ? strings.t("badge.system") : "", root.current.description].filter(function(s) { return s !== "" }).join(" · ") : ""
                color: root.dim
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WordWrap
              }
            }

            StateDot {
              jobState: root.current ? root.current.state : ""
              Layout.alignment: Qt.AlignTop
              Layout.topMargin: Style.space(6)
            }
            PlainText {
              text: root.current ? root.stateText(root.current.state) : ""
              color: root.current && root.current.failed ? root.urgent : root.foreground
              font.pixelSize: Style.font.bodySmall
              Layout.alignment: Qt.AlignTop
              Layout.topMargin: Style.space(2)
            }
          }

          TextField {
            id: noteField
            visible: root.detailsKey !== ""
            width: parent.width
            readonly property string saved: root.current ? root.current.note : ""
            placeholderText: strings.t("notePlaceholder")
            maximumLength: 300
            foreground: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            onSavedChanged: if (!activeFocus) text = saved
            Component.onCompleted: text = saved
            function save() {
              var value = text.replace(/\s+/g, " ").trim()
              if (root.current && value !== saved) root.edit(root.current, "note", value)
            }
            onAccepted: { save(); keys.forceActiveFocus() }
            onEditingFinished: save()
            Keys.onEscapePressed: { text = saved; keys.forceActiveFocus() }
            Connections {
              target: root
              function onDetailsKeyChanged() { noteField.text = noteField.saved }
            }
          }

          Flow {
            visible: root.detailsKey !== ""
            width: parent.width
            spacing: Style.space(6)

            ActionButton {
              iconText: root.current && Model.isActive(root.current.state) ? "\u{F04DB}" : "\u{F040A}"
              text: root.current && Model.isActive(root.current.state) ? strings.t("action.stop") : strings.t("action.start")
              onClicked: root.startStop(root.current)
            }
            ActionButton {
              visible: !!root.current && root.current.kind !== "timer"
              iconText: "\u{F0709}"
              text: strings.t("action.restart")
              onClicked: root.act(root.current, "restart")
            }
            ActionButton {
              visible: !!root.current && root.current.kind === "timer"
              iconText: "\u{F1AE0}"
              text: strings.t("action.run")
              onClicked: root.act(root.current, "run")
            }
            ActionButton {
              iconText: "\u{F09AA}"
              text: strings.t("action.logs")
              onClicked: root.followLogs(root.current)
            }
            ActionButton {
              visible: !!root.details && root.details.key === root.detailsKey && root.details.fragment !== ""
              iconText: "\u{F09EE}"
              text: strings.t("action.unitFile")
              onClicked: root.openUnitFile(root.current)
            }
            ActionButton {
              iconText: root.current && root.current.pinned ? "\u{F0404}" : "\u{F0403}"
              text: root.current && root.current.pinned ? strings.t("action.unpin") : strings.t("action.pin")
              onClicked: root.togglePin(root.current)
            }
            ActionButton {
              iconText: root.current && root.current.hidden ? "\u{F0208}" : "\u{F0209}"
              text: root.current && root.current.hidden ? strings.t("action.unhide") : strings.t("action.hide")
              onClicked: root.toggleHide(root.current)
            }
          }

          RowLayout {
            visible: !!root.current && root.detailsKey !== "" && root.current.canEnable && root.current.kind !== "transient"
            width: parent.width
            spacing: Style.space(10)

            PlainText {
              Layout.fillWidth: true
              text: root.current && root.current.scope === "system" ? strings.t("action.atBoot") : strings.t("action.atLogin")
              font.pixelSize: Style.font.body
            }
            ToggleSwitch {
              id: loginSwitch
              checked: root.enabledOn(root.current)
              busy: actionProc.running && (actionProc.verb === "enable" || actionProc.verb === "disable")
              foreground: root.foreground
              onToggled: root.act(root.current, root.enabledOn(root.current) ? "disable" : "enable")
              PanelToolTip {
                visible: loginSwitch.containsMouse && !!root.current && root.current.scope === "system"
                text: strings.t("action.needsPassword")
                fontFamily: root.fontFamily
              }
            }
          }

          PanelSeparator { visible: root.detailsKey !== ""; foreground: root.foreground }

          Column {
            visible: root.detailsKey !== ""
            width: parent.width
            spacing: Style.space(5)

            Repeater {
              model: root.detailsKey !== "" ? root.infoRows(root.details && root.details.key === root.detailsKey ? root.details : null) : []
              delegate: RowLayout {
                required property var modelData
                width: column.width
                spacing: Style.space(10)
                PlainText {
                  Layout.preferredWidth: Style.space(92)
                  Layout.alignment: Qt.AlignTop
                  text: modelData.label
                  color: root.dim
                  font.pixelSize: Style.font.bodySmall
                }
                PlainText {
                  Layout.fillWidth: true
                  text: modelData.value
                  font.pixelSize: Style.font.bodySmall
                  wrapMode: Text.WrapAnywhere
                }
              }
            }
          }

          PanelSectionHeader {
            visible: root.detailsKey !== ""
            width: parent.width
            text: strings.t("logs.title")
            foreground: root.foreground
            fontFamily: root.fontFamily
          }

          Rectangle {
            visible: root.detailsKey !== ""
            width: parent.width
            implicitHeight: logText.implicitHeight + Style.space(16)
            radius: Style.cornerRadius > 0 ? Style.space(6) : 0
            color: Qt.alpha(root.foreground, 0.05)

            PlainText {
              id: logText
              x: Style.space(8)
              y: Style.space(8)
              width: parent.width - Style.space(16)
              readonly property var lines: root.details && root.details.key === root.detailsKey ? root.details.logs : []
              text: lines.length > 0 ? lines.slice(-25).join("\n") : strings.t("logs.empty")
              color: lines.length > 0 ? root.foreground : root.dim
              font.pixelSize: Style.font.caption
              wrapMode: Text.WrapAnywhere
            }
          }

          RowLayout {
            visible: root.detailsKey !== "" && !!root.details && root.details.unitFile !== ""
            width: parent.width
            PanelSectionHeader {
              Layout.fillWidth: true
              text: strings.t("unitFile.title")
              foreground: root.foreground
              fontFamily: root.fontFamily
            }
            Button {
              text: root.showUnitFile ? strings.t("unitFile.hide") : strings.t("unitFile.show")
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              onClicked: root.showUnitFile = !root.showUnitFile
            }
          }

          Rectangle {
            visible: root.detailsKey !== "" && root.showUnitFile && !!root.details && root.details.unitFile !== ""
            width: parent.width
            implicitHeight: unitText.implicitHeight + Style.space(16)
            radius: Style.cornerRadius > 0 ? Style.space(6) : 0
            color: Qt.alpha(root.foreground, 0.05)

            PlainText {
              id: unitText
              x: Style.space(8)
              y: Style.space(8)
              width: parent.width - Style.space(16)
              text: root.details ? root.details.unitFile : ""
              font.pixelSize: Style.font.caption
              wrapMode: Text.WrapAnywhere
            }
          }

          PlainText {
            visible: root.detailsKey !== ""
            width: parent.width
            text: strings.t("hints.details")
            color: root.dim
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }
      }
    }
  }

  // ---------------------------------------------------------------- components

  // All of this plugin's text is plain: job names, notes, logs and unit files
  // are data, never markup.
  component PlainText: Text {
    textFormat: Text.PlainText
    color: root.foreground
    font.family: root.fontFamily
    font.pixelSize: Style.font.body
  }

  component Message: PlainText {
    width: parent ? parent.width : 0
    text: root.message
    color: root.messageIsError ? root.urgent : root.dim
    font.pixelSize: Style.font.bodySmall
    wrapMode: Text.WordWrap
  }

  component StateDot: Rectangle {
    property string jobState: ""
    readonly property real size: Math.round(Style.space(8))
    implicitWidth: size
    implicitHeight: size
    width: size
    height: size
    radius: size / 2
    color: root.toneColor(jobState)
    border.width: Model.tone(jobState) === "idle" ? Math.max(1, Style.space(1)) : 0
    border.color: root.dim
  }

  component ActionButton: Button {
    foreground: root.foreground
    fontFamily: root.fontFamily
    fontSize: Style.font.bodySmall
    iconSize: Style.font.body
    bordered: true
    enabled: !actionProc.running
  }

  component JobRow: CursorSurface {
    id: jobRow
    property var job: null
    property int rowIndex: -1

    hasCursor: root.cursorActive && root.cursor === rowIndex
    foreground: root.foreground
    implicitHeight: job ? rowLayout.implicitHeight + Style.spacing.rowPaddingX : 0

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: { root.cursorActive = true; root.cursor = jobRow.rowIndex }
      onClicked: root.openDetails(jobRow.job)
    }

    RowLayout {
      id: rowLayout
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      StateDot {
        jobState: jobRow.job ? jobRow.job.state : ""
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(1)

        PlainText {
          Layout.fillWidth: true
          text: jobRow.job ? jobRow.job.name : ""
          elide: Text.ElideRight
        }
        PlainText {
          Layout.fillWidth: true
          visible: text !== ""
          text: jobRow.job ? root.subline(jobRow.job) : ""
          color: jobRow.job && jobRow.job.note !== "" ? Qt.alpha(root.foreground, 0.8) : root.dim
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      ColumnLayout {
        spacing: Style.space(1)
        Layout.alignment: Qt.AlignVCenter

        PlainText {
          Layout.alignment: Qt.AlignRight
          text: jobRow.job ? root.stateText(jobRow.job.state) : ""
          color: jobRow.job && jobRow.job.failed ? root.urgent : root.foreground
          font.pixelSize: Style.font.bodySmall
        }
        PlainText {
          Layout.alignment: Qt.AlignRight
          visible: text !== ""
          text: jobRow.job ? root.timingText(jobRow.job) : ""
          color: root.dim
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
