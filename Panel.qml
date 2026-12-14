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
// Colours come from the current theme's colors.toml (green for running, blue
// for scheduled, red for failed...), falling back to the shell's accent and
// urgent colours, and follow theme changes.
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
  readonly property int scheduledCount: Model.countState(groups, ["scheduled"])
  property int cursor: 0
  property bool cursorActive: false
  property real now: Date.now() / 1000

  // ---- details state: "" shows the list
  property string detailsKey: ""
  property var details: null
  readonly property var current: details && details.key === detailsKey ? details : findJob(detailsKey)
  readonly property var currentDetails: details && details.key === detailsKey ? details : null
  property bool showUnitFile: false

  // ---- feedback
  property string message: ""
  property bool messageIsError: false

  // ---- colours
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color accent: Commons.Color.accent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  property var palette: ({})
  function themed(name, fallback) { return palette[name] ? palette[name] : fallback }
  readonly property color green: themed("green", accent)
  readonly property color red: themed("red", urgent)
  readonly property color yellow: themed("yellow", Commons.Color.warning)
  readonly property color blue: themed("blue", accent)
  readonly property color cyan: themed("cyan", accent)
  readonly property color magenta: themed("magenta", accent)
  readonly property color orange: themed("orange", Commons.Color.warning)
  readonly property real round: Style.cornerRadius > 0 ? Style.space(6) : 0

  // Content items, null until the panel first opens.
  readonly property Item flick: panel.loadedContent ? panel.loadedContent.flick : null
  readonly property Item rowsRepeater: panel.loadedContent ? panel.loadedContent.rowsRepeater : null
  readonly property Item noteField: panel.loadedContent ? panel.loadedContent.noteField : null
  readonly property Item column: panel.loadedContent ? panel.loadedContent.column : null

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  FileView {
    id: themeColors
    path: Commons.Color.currentThemePath + "/colors.toml"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.palette = Model.parseThemeColors(text())
    onLoadFailed: root.palette = ({})
  }
  // A theme switch changes the shell's colours too; read the file again then.
  Connections {
    target: Commons.Color
    function onAccentChanged() { themeColors.reload() }
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---------------------------------------------------------------- look

  function stateColor(state) {
    if (state === "failed") return root.red
    if (state === "running") return root.green
    if (state === "starting" || state === "stopping") return root.yellow
    if (state === "scheduled") return root.blue
    if (state === "done") return root.cyan
    return root.dim
  }

  // The job's icon: what kind of job it is.
  function kindGlyph(job) {
    if (!job) return ""
    if (job.kind === "transient") return "\u{F14DF}"   // md-rocket_launch_outline
    if (job.kind === "timer") return "\u{F051B}"       // md-timer_outline
    if (job.scope === "system") return "\u{F0499}"     // md-shield_outline
    return "\u{F08BB}"                                 // md-cog_outline
  }

  function groupGlyph(group) {
    return ({ running: "\u{F14DF}", services: "\u{F08BB}", timers: "\u{F16E1}", system: "\u{F0499}", others: "\u{F08D6}" })[group] || ""
  }

  function groupColor(group) {
    return ({ running: root.magenta, services: root.cyan, timers: root.blue, system: root.orange })[group] || root.dim
  }

  function logColor(level) {
    if (level === "error") return root.red
    if (level === "warning") return root.yellow
    if (level === "good") return root.green
    if (level === "quiet") return root.dim
    return root.foreground
  }

  // ---------------------------------------------------------------- text

  function fmt(n, decimals) { return Commons.I18n.formatNumber(n, decimals || 0) }
  function span(seconds) { return Model.spanText(seconds, strings.tn, root.fmt) }
  function stateText(state) { return state ? strings.t("state." + state) : "" }
  function timingText(job) {
    var t = Model.timing(job, root.now)
    return t ? strings.t(t[0]).arg(root.span(t[1])) : ""
  }
  // The row's second line: badges, then your note, or else the description.
  function subline(job) {
    var parts = []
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
    var add = function(key, value, tint) {
      if (value !== undefined && value !== null && String(value) !== "") rows.push({ label: strings.t(key), value: String(value), tint: tint || "" })
    }
    if (d.failed && d.result && d.result !== "success") add("info.result", d.result, "error")
    if (d.kind === "timer") {
      add("info.nextRun", d.nextRun > root.now ? strings.t("info.in").arg(root.span(d.nextRun - root.now))
        : (d.state === "scheduled" ? strings.t("info.notScheduled") : strings.t("info.never")), d.nextRun > root.now ? "waiting" : "")
      add("info.lastRun", d.lastRun > 0 ? root.ago(d.lastRun) : strings.t("info.notSinceBoot"))
      add("info.starts", d.service)
    } else if (d.started > 0 && (d.runState === "running" || d.runState === "done")) {
      add("info.since", root.ago(d.started))
    }
    if (d.pid > 0) add("info.pid", d.pid)
    if (d.exitStatus >= 0 && d.runState !== "running" && (d.started > 0 || d.stopped > 0)) {
      var ok = d.exitStatus === 0 && d.result === "success"
      add("info.lastExit", ok ? strings.t("info.exitOk") : strings.t("info.exitCode").arg(d.exitStatus), ok ? "good" : "error")
    }
    if (d.restarts > 0) add("info.restarts", root.fmt(d.restarts), "warning")
    if (d.memory >= 0) add("info.memory", Model.bytes(d.memory, root.fmt))
    if (d.vram > 0) add("info.vram", Model.bytes(d.vram, root.fmt))
    if (d.cpuNs >= 0) add("info.cpu", d.cpuNs < 60e9 ? root.fmt(d.cpuNs / 1e9, 1) + " s" : root.span(d.cpuNs / 1e9))
    if (d.tasks > 0) add("info.tasks", root.fmt(d.tasks))
    add("info.runAs", d.runAs)
    add("info.command", d.command, "code")
    add("info.file", d.fragment, "code")
    add("info.dropIns", d.dropIns, "code")
    add("info.docs", d.documentation)
    return rows
  }

  function tintColor(tint) {
    if (tint === "error") return root.red
    if (tint === "good") return root.green
    if (tint === "warning") return root.yellow
    if (tint === "waiting") return root.blue
    if (tint === "code") return root.cyan
    return root.foreground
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
    slideIn.direction = 1
    slideIn.restart()
    root.fetchDetails()
  }

  function back() {
    root.detailsKey = ""
    root.details = null
    root.say("", false)
    slideIn.direction = -1
    slideIn.restart()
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

  // Moving between the list and a job's details: the new view comes in from
  // the side it lives on (details to the right of the list) and fades up.
  ParallelAnimation {
    id: slideIn
    property int direction: 1
    NumberAnimation {
      target: root.column; property: "x"
      from: Style.space(14) * slideIn.direction * (Commons.I18n.rightToLeft ? -1 : 1); to: 0
      duration: Style.duration(180); easing.type: Easing.Bezier; easing.bezierCurve: Style.easeOut
    }
    NumberAnimation {
      target: root.column; property: "opacity"
      from: 0; to: 1
      duration: Style.duration(180); easing.type: Easing.OutCubic
    }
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

  // Monochrome like the rest of the bar; urgent with a count on failure.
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
    contentWidth: panel.fittedContentWidth(Style.space(480))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(660))

    content: PanelKeyCatcher {
      id: keys
      property alias flick: flick
      property alias rowsRepeater: rowsRepeater
      property alias noteField: noteField
      property alias column: column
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

          RowLayout {
            visible: root.detailsKey === ""
            width: parent.width
            spacing: Style.space(12)

            Tile {
              glyph: root.failedCount > 0 ? "\u{F1937}" : "\u{F1935}"
              tint: root.failedCount > 0 ? root.red : root.accent
              size: Style.space(44)
              Layout.alignment: Qt.AlignTop
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(6)

              PlainText {
                text: strings.t("title")
                font.pixelSize: Style.font.title
                font.bold: true
              }

              PlainText {
                visible: !root.loaded || root.jobTotal === 0
                text: !root.loaded ? strings.t("summary.loading") : strings.t("summary.none")
                color: root.dim
                font.pixelSize: Style.font.bodySmall
              }

              Flow {
                visible: root.loaded && root.jobTotal > 0
                Layout.fillWidth: true
                spacing: Style.space(6)

                Pill {
                  visible: root.failedCount > 0
                  glyph: "\u{F05D6}"
                  label: strings.tn("summary.failed", root.failedCount).arg(root.fmt(root.failedCount))
                  tint: root.red
                }
                Pill {
                  visible: root.runningCount > 0
                  glyph: "\u{F040D}"
                  label: strings.tn("chip.running", root.runningCount).arg(root.fmt(root.runningCount))
                  tint: root.green
                }
                Pill {
                  visible: root.scheduledCount > 0
                  glyph: "\u{F0150}"
                  label: strings.tn("chip.scheduled", root.scheduledCount).arg(root.fmt(root.scheduledCount))
                  tint: root.blue
                }
                Pill {
                  visible: root.failedCount === 0
                  glyph: "\u{F05E1}"
                  label: strings.t("chip.allGood")
                  tint: root.green
                  subtle: true
                }
              }
            }
          }

          Message { visible: root.message !== "" }

          PlainText {
            visible: root.detailsKey === "" && root.loaded && root.loadFailed
            width: parent.width
            text: strings.t("loadError")
            color: root.red
            wrapMode: Text.WordWrap
          }

          Column {
            visible: root.detailsKey === ""
            width: parent.width
            spacing: Style.space(3)

            Repeater {
              id: rowsRepeater
              model: root.rows
              delegate: Item {
                id: rowItem
                required property var modelData
                readonly property int jobIndex: modelData.header ? -1 : modelData.jobIndex
                width: column.width
                implicitHeight: modelData.header ? groupHeader.implicitHeight + Style.space(14) : jobRow.implicitHeight

                GroupHeader {
                  id: groupHeader
                  visible: rowItem.modelData.header
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.bottom: parent.bottom
                  anchors.bottomMargin: Style.space(4)
                  group: rowItem.modelData.header ? rowItem.modelData.group : ""
                  count: rowItem.modelData.header ? rowItem.modelData.count : 0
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
            iconText: root.showAll ? "\u{F0209}" : "\u{F0208}"
            tooltipText: root.showAll ? "" : strings.t("showAllHint")
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            iconSize: Style.font.body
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
            spacing: Style.space(10)

            PanelActionButton {
              iconText: Commons.I18n.rightToLeft ? "\u{F0142}" : "\u{F0141}"
              tooltipText: strings.t("back")
              foreground: root.foreground
              fontFamily: root.fontFamily
              Layout.alignment: Qt.AlignVCenter
              onClicked: root.back()
            }

            Tile {
              glyph: root.kindGlyph(root.current)
              tint: root.stateColor(root.current ? root.current.state : "")
              size: Style.space(44)
              Layout.alignment: Qt.AlignVCenter
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(4)

              PlainText {
                Layout.fillWidth: true
                text: root.current ? root.current.name : ""
                font.pixelSize: Style.font.subtitle
                font.bold: true
                elide: Text.ElideRight
              }
              Flow {
                Layout.fillWidth: true
                spacing: Style.space(6)
                Pill {
                  label: root.current ? root.stateText(root.current.state) : ""
                  tint: root.stateColor(root.current ? root.current.state : "")
                  dot: true
                }
                Pill {
                  visible: !!root.current && root.current.scope === "system"
                  label: strings.t("badge.system")
                  tint: root.orange
                  subtle: true
                }
                Pill {
                  visible: !!root.current && root.current.kind === "transient"
                  label: strings.t("badge.oneOff")
                  tint: root.magenta
                  subtle: true
                }
                Pill {
                  visible: !!root.current && root.current.kind === "timer"
                  label: strings.t("badge.timer")
                  tint: root.blue
                  subtle: true
                }
                Pill {
                  visible: !!root.current && root.current.pinned
                  glyph: "\u{F0403}"
                  label: strings.t("badge.pinned")
                  tint: root.accent
                  subtle: true
                }
              }
            }
          }

          PlainText {
            visible: root.detailsKey !== "" && !!root.current && root.current.description !== ""
            width: parent.width
            text: root.current ? root.current.description : ""
            color: root.dim
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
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
              readonly property bool stopping: !!root.current && Model.isActive(root.current.state)
              iconText: stopping ? "\u{F04DB}" : "\u{F040A}"
              text: stopping ? strings.t("action.stop") : strings.t("action.start")
              tint: stopping ? root.red : root.green
              onClicked: root.startStop(root.current)
            }
            ActionButton {
              visible: !!root.current && root.current.kind !== "timer"
              iconText: "\u{F0709}"
              text: strings.t("action.restart")
              tint: root.yellow
              onClicked: root.act(root.current, "restart")
            }
            ActionButton {
              visible: !!root.current && root.current.kind === "timer"
              iconText: "\u{F1AE0}"
              text: strings.t("action.run")
              tint: root.blue
              onClicked: root.act(root.current, "run")
            }
            ActionButton {
              iconText: "\u{F09AA}"
              text: strings.t("action.logs")
              onClicked: root.followLogs(root.current)
            }
            ActionButton {
              visible: !!root.currentDetails && root.currentDetails.fragment !== ""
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
              accent: root.green
              onToggled: root.act(root.current, root.enabledOn(root.current) ? "disable" : "enable")
              PanelToolTip {
                visible: loginSwitch.containsMouse && !!root.current && root.current.scope === "system"
                text: strings.t("action.needsPassword")
                fontFamily: root.fontFamily
              }
            }
          }

          // Status, resources and where it comes from, on a card.
          Card {
            visible: root.detailsKey !== "" && infoRepeater.count > 0
            width: parent.width
            implicitHeight: infoColumn.implicitHeight + Style.space(20)

            Column {
              id: infoColumn
              x: Style.space(12)
              y: Style.space(10)
              width: parent.width - Style.space(24)
              spacing: Style.space(6)

              Repeater {
                id: infoRepeater
                model: root.detailsKey !== "" ? root.infoRows(root.currentDetails) : []
                delegate: RowLayout {
                  required property var modelData
                  width: infoColumn.width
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
                    color: root.tintColor(modelData.tint)
                    font.pixelSize: Style.font.bodySmall
                    wrapMode: Text.WrapAnywhere
                  }
                }
              }
            }
          }

          SectionTitle {
            visible: root.detailsKey !== ""
            width: parent.width
            glyph: "\u{F09AA}"
            text: strings.t("logs.title")
            tint: root.cyan
          }

          // Recent journal lines: time dimmed, the program in its colour, and
          // the message red or yellow when it sounds like trouble.
          Card {
            visible: root.detailsKey !== ""
            width: parent.width
            implicitHeight: logColumn.implicitHeight + Style.space(20)

            Column {
              id: logColumn
              x: Style.space(12)
              y: Style.space(10)
              width: parent.width - Style.space(24)
              spacing: Style.space(3)
              readonly property var lines: root.currentDetails ? root.currentDetails.logs.slice(-25) : []

              PlainText {
                visible: logColumn.lines.length === 0
                text: root.currentDetails ? strings.t("logs.empty") : strings.t("summary.loading")
                color: root.dim
                font.pixelSize: Style.font.caption
              }

              Repeater {
                model: logColumn.lines
                delegate: RowLayout {
                  required property var modelData
                  readonly property var parts: Model.logParts(modelData)
                  width: logColumn.width
                  spacing: Style.space(8)
                  PlainText {
                    visible: parts.time !== ""
                    Layout.alignment: Qt.AlignTop
                    text: parts.time
                    color: root.dim
                    font.pixelSize: Style.font.caption
                  }
                  PlainText {
                    Layout.fillWidth: true
                    text: parts.ident !== "" ? parts.ident + "  " + parts.message : parts.message
                    color: root.logColor(parts.level)
                    font.pixelSize: Style.font.caption
                    wrapMode: Text.WrapAnywhere
                  }
                }
              }
            }
          }

          RowLayout {
            visible: root.detailsKey !== "" && !!root.currentDetails && root.currentDetails.unitFile !== ""
            width: parent.width
            SectionTitle {
              Layout.fillWidth: true
              glyph: "\u{F09EE}"
              text: strings.t("unitFile.title")
              tint: root.magenta
            }
            Button {
              text: root.showUnitFile ? strings.t("unitFile.hide") : strings.t("unitFile.show")
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              onClicked: root.showUnitFile = !root.showUnitFile
            }
          }

          // The unit file with sections, keys and comments told apart.
          Card {
            visible: root.detailsKey !== "" && root.showUnitFile && !!root.currentDetails && root.currentDetails.unitFile !== ""
            width: parent.width
            implicitHeight: unitColumn.implicitHeight + Style.space(20)

            Column {
              id: unitColumn
              x: Style.space(12)
              y: Style.space(10)
              width: parent.width - Style.space(24)
              spacing: Style.space(1)

              Repeater {
                model: root.showUnitFile && root.currentDetails ? root.currentDetails.unitFile.split("\n").slice(0, 400) : []
                delegate: RowLayout {
                  required property var modelData
                  readonly property var line: Model.unitFileLine(modelData)
                  width: unitColumn.width
                  spacing: 0
                  PlainText {
                    visible: line.key !== ""
                    Layout.alignment: Qt.AlignTop
                    text: line.key
                    color: root.cyan
                    font.pixelSize: Style.font.caption
                  }
                  PlainText {
                    Layout.fillWidth: true
                    text: line.value === "" && line.key === "" ? " " : line.value
                    color: line.kind === "comment" ? root.dim : (line.kind === "section" ? root.magenta : root.foreground)
                    font.pixelSize: Style.font.caption
                    font.bold: line.kind === "section"
                    wrapMode: Text.WrapAnywhere
                  }
                }
              }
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
    color: root.messageIsError ? root.red : root.green
    font.pixelSize: Style.font.bodySmall
    wrapMode: Text.WordWrap
  }

  // A glyph on a tinted square: a job's kind in its state's colour.
  component Tile: Rectangle {
    property string glyph: ""
    property color tint: root.foreground
    property real size: Style.space(32)
    implicitWidth: size
    implicitHeight: size
    width: size
    height: size
    radius: root.round > 0 ? Math.round(size * 0.28) : 0
    color: Qt.alpha(tint, 0.14)
    border.width: Math.max(1, Style.space(1))
    border.color: Qt.alpha(tint, 0.35)
    Behavior on color { ColorAnimation { duration: Style.duration(160) } }

    PlainText {
      anchors.centerIn: parent
      text: parent.glyph
      color: parent.tint
      font.pixelSize: Math.round(parent.size * 0.52)
    }
  }

  // A small tinted label: a state, a count, a badge.
  component Pill: Rectangle {
    id: pill
    property string glyph: ""
    property string label: ""
    property color tint: root.foreground
    property bool dot: false
    property bool subtle: false
    implicitWidth: pillRow.implicitWidth + Style.space(14)
    implicitHeight: pillRow.implicitHeight + Style.space(6)
    radius: root.round > 0 ? height / 2 : 0
    color: Qt.alpha(tint, subtle ? 0.08 : 0.16)
    border.width: subtle ? 0 : Math.max(1, Style.space(1))
    border.color: Qt.alpha(tint, 0.3)

    Row {
      id: pillRow
      anchors.centerIn: parent
      spacing: Style.space(5)
      Rectangle {
        visible: pill.dot
        anchors.verticalCenter: parent.verticalCenter
        width: Style.space(6)
        height: width
        radius: root.round > 0 ? width / 2 : 0
        color: pill.tint
      }
      PlainText {
        visible: pill.glyph !== ""
        anchors.verticalCenter: parent.verticalCenter
        text: pill.glyph
        color: pill.tint
        font.pixelSize: Style.font.bodySmall
      }
      PlainText {
        anchors.verticalCenter: parent.verticalCenter
        text: pill.label
        color: pill.tint
        font.pixelSize: Style.font.caption
        font.bold: !pill.subtle
      }
    }
  }

  component Card: Rectangle {
    radius: root.round
    color: Qt.alpha(root.foreground, 0.045)
    border.width: Math.max(1, Style.space(1))
    border.color: Qt.alpha(root.foreground, 0.08)
  }

  component SectionTitle: Row {
    property string glyph: ""
    property string text: ""
    property color tint: root.foreground
    spacing: Style.space(6)
    PlainText {
      text: parent.glyph
      color: parent.tint
      font.pixelSize: Style.font.body
      anchors.verticalCenter: parent.verticalCenter
    }
    PlainText {
      text: parent.text
      color: root.foreground
      font.pixelSize: Style.font.bodySmall
      font.bold: true
      anchors.verticalCenter: parent.verticalCenter
    }
  }

  // A group's heading: its icon in the group's colour, name, count, and a rule.
  component GroupHeader: RowLayout {
    id: gh
    property string group: ""
    property int count: 0
    readonly property color tint: root.groupColor(group)
    spacing: Style.space(8)

    PlainText {
      text: root.groupGlyph(gh.group)
      color: gh.tint
      font.pixelSize: Style.font.body
    }
    PlainText {
      text: gh.group !== "" ? strings.t("group." + gh.group) : ""
      color: root.foreground
      font.pixelSize: Style.font.bodySmall
      font.bold: true
    }
    Pill {
      label: root.fmt(gh.count)
      tint: gh.tint
      subtle: true
    }
    Rectangle {
      Layout.fillWidth: true
      Layout.alignment: Qt.AlignVCenter
      height: Math.max(1, Style.space(1))
      color: Qt.alpha(gh.tint, 0.25)
    }
  }

  component ActionButton: Button {
    id: ab
    property color tint: root.foreground
    readonly property bool tinted: tint !== root.foreground
    foreground: tint
    background: tinted ? Qt.alpha(tint, 0.12) : "transparent"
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
    readonly property color tint: root.stateColor(job ? job.state : "")
    readonly property bool failed: !!job && job.failed

    hasCursor: root.cursorActive && root.cursor === rowIndex
    foreground: root.foreground
    implicitHeight: job ? rowLayout.implicitHeight + Style.space(14) : 0

    // A failed job stands out: a red wash and a bar on its leading edge.
    Rectangle {
      anchors.fill: parent
      visible: jobRow.failed
      radius: parent.radius
      color: Qt.alpha(root.red, 0.07)
    }
    Rectangle {
      visible: jobRow.failed
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: Math.max(2, Style.space(3))
      color: root.red
    }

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
      spacing: Style.space(12)

      Tile {
        glyph: root.kindGlyph(jobRow.job)
        tint: jobRow.tint
        size: Style.space(32)
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(2)

        PlainText {
          Layout.fillWidth: true
          text: jobRow.job ? jobRow.job.name : ""
          font.bold: jobRow.failed
          elide: Text.ElideRight
        }
        PlainText {
          Layout.fillWidth: true
          visible: text !== ""
          text: jobRow.job ? root.subline(jobRow.job) : ""
          color: jobRow.job && jobRow.job.note !== "" ? Qt.alpha(root.foreground, 0.8) : root.dim
          font.pixelSize: Style.font.caption
          font.italic: !!jobRow.job && jobRow.job.note !== ""
          elide: Text.ElideRight
        }
      }

      ColumnLayout {
        spacing: Style.space(3)
        Layout.alignment: Qt.AlignVCenter

        Pill {
          Layout.alignment: Qt.AlignRight
          label: jobRow.job ? root.stateText(jobRow.job.state) : ""
          tint: jobRow.tint
          dot: true
          subtle: !jobRow.failed && Model.tone(jobRow.job ? jobRow.job.state : "") === "idle"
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
