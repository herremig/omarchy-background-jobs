.pragma library

// Pure helpers for Background Jobs' panel, tested with node (tests/model.test.mjs).
// Anything that shows text takes the translation functions as arguments, so
// it stays free of QML and re-renders when the language changes.

var GROUPS = ["running", "services", "timers", "system"]

function clip(value, max) {
  return String(value === undefined || value === null ? "" : value).slice(0, max)
}

// The helper's JSON, bounded and with every field given a type, so a
// malformed or hostile payload can't break bindings.
function parseList(text) {
  var data
  try {
    data = JSON.parse(String(text).slice(0, 4194304))
  } catch (err) {
    return null
  }
  if (!data || data.ok !== true) return null
  var groups = []
  var src = Array.isArray(data.groups) ? data.groups : []
  for (var i = 0; i < src.length && i < 8; i++) {
    var g = src[i] || {}
    if (GROUPS.indexOf(g.id) === -1) continue
    var jobs = (Array.isArray(g.jobs) ? g.jobs : []).slice(0, 400).map(normalizeJob).filter(function(j) { return j !== null })
    if (jobs.length > 0) groups.push({ id: g.id, jobs: jobs })
  }
  return {
    groups: groups,
    others: (Array.isArray(data.others) ? data.others : []).slice(0, 600).map(normalizeJob).filter(function(j) { return j !== null }),
    failedCount: Math.max(0, Number(data.failedCount) || 0),
    runningCount: Math.max(0, Number(data.runningCount) || 0)
  }
}

function normalizeJob(j) {
  if (!j || typeof j !== "object") return null
  var scope = j.scope === "system" ? "system" : (j.scope === "user" ? "user" : "")
  var unit = clip(j.unit, 200)
  if (scope === "" || !/^[A-Za-z0-9:_.@\\-]+\.(service|timer)$/.test(unit)) return null
  return {
    key: scope + ":" + unit,
    scope: scope,
    unit: unit,
    kind: ["service", "timer", "transient"].indexOf(j.kind) !== -1 ? j.kind : "service",
    origin: clip(j.origin, 20),
    name: clip(j.name, 120) || unit,
    description: clip(j.description, 200),
    note: clip(j.note, 300),
    state: clip(j.state, 20),
    failed: j.failed === true,
    enabled: clip(j.enabled, 30),
    canEnable: j.canEnable === true,
    pinned: j.pinned === true,
    hidden: j.hidden === true,
    since: Number(j.since) || 0,
    nextRun: Number(j.nextRun) || 0,
    lastRun: Number(j.lastRun) || 0,
    service: clip(j.service, 200)
  }
}

function parseDetails(text) {
  var data
  try {
    data = JSON.parse(String(text).slice(0, 1048576))
  } catch (err) {
    return null
  }
  if (!data || data.ok !== true) return null
  var job = normalizeJob(data)
  if (!job) return null
  var num = function(v) { return typeof v === "number" && isFinite(v) && v >= 0 ? v : -1 }
  job.documentation = clip(data.documentation, 300)
  job.fragment = clip(data.fragment, 400)
  job.dropIns = clip(data.dropIns, 600)
  job.editable = data.editable === true
  job.runUnit = clip(data.runUnit, 200)
  job.runState = clip(data.runState, 20)
  job.pid = num(data.pid)
  job.started = num(data.started)
  job.stopped = num(data.stopped)
  job.exitCode = clip(data.exitCode, 20)
  job.exitStatus = num(data.exitStatus)
  job.result = clip(data.result, 40)
  job.restarts = num(data.restarts)
  job.memory = num(data.memory)
  job.cpuNs = num(data.cpuNs)
  job.tasks = num(data.tasks)
  job.vram = num(data.vram)
  job.command = clip(data.command, 2000)
  job.runAs = clip(data.runAs, 60)
  job.logs = (Array.isArray(data.logs) ? data.logs : []).slice(-60).map(function(l) { return clip(l, 400) })
  job.unitFile = clip(data.unitFile, 17000)
  return job
}

// Groups and their jobs as one list of rows: a header row per group, then
// its jobs. Jobs carry `jobIndex`, the keyboard cursor's position.
function flatten(groups, others) {
  var rows = []
  var n = 0
  for (var i = 0; i < groups.length; i++) {
    rows.push({ header: true, group: groups[i].id, count: groups[i].jobs.length })
    for (var j = 0; j < groups[i].jobs.length; j++) rows.push({ header: false, job: groups[i].jobs[j], jobIndex: n++ })
  }
  if (others && others.length > 0) {
    rows.push({ header: true, group: "others", count: others.length })
    for (var k = 0; k < others.length; k++) rows.push({ header: false, job: others[k], jobIndex: n++ })
  }
  return rows
}

function jobAt(rows, index) {
  for (var i = 0; i < rows.length; i++) if (!rows[i].header && rows[i].jobIndex === index) return rows[i].job
  return null
}

function jobCount(rows) {
  var n = 0
  for (var i = 0; i < rows.length; i++) if (!rows[i].header) n++
  return n
}

// A span of time as its largest unit: {unit: "s"|"m"|"h"|"d", n}.
function span(seconds) {
  var s = Math.max(0, Math.round(Math.abs(seconds)))
  if (s < 60) return { unit: "s", n: s }
  if (s < 3600) return { unit: "m", n: Math.floor(s / 60) }
  if (s < 172800) return { unit: "h", n: Math.floor(s / 3600) }
  return { unit: "d", n: Math.floor(s / 86400) }
}

// "3 h" through the plural catalogue: tn("unit.h", 3) -> "%1 h".
function spanText(seconds, tn, formatNumber) {
  var p = span(seconds)
  return String(tn("unit." + p.unit, p.n)).replace("%1", formatNumber(p.n))
}

function bytes(n, formatNumber) {
  if (!(n >= 0)) return ""
  var units = ["B", "KiB", "MiB", "GiB", "TiB"]
  var i = 0
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i++ }
  return formatNumber(n, i === 0 || n >= 100 ? 0 : 1) + " " + units[i]
}

// What the row's state dot means: "failed", "busy", "running", "waiting", "idle".
function tone(state) {
  if (state === "failed") return "failed"
  if (state === "starting" || state === "stopping") return "busy"
  if (state === "running") return "running"
  if (state === "scheduled") return "waiting"
  return "idle"
}

function isActive(state) {
  return state === "running" || state === "starting" || state === "scheduled" || state === "done"
}

// The row's timing line, as [key, seconds] for the panel to translate:
// a timer's next run, a running job's uptime, or when it last ran.
function timing(job, now) {
  if (!job || !(now > 0)) return null
  if (job.kind === "timer") {
    if (job.state === "running" && job.since > 0) return ["timing.runningFor", now - job.since]
    if (job.nextRun > now) return ["timing.next", job.nextRun - now]
    if (job.lastRun > 0) return ["timing.ran", now - job.lastRun]
    return null
  }
  if (job.state === "running" && job.since > 0) return ["timing.for", now - job.since]
  if (job.state === "done" && job.since > 0) return ["timing.ran", now - job.since]
  if ((job.state === "stopped" || job.state === "failed") && job.since > 0) return ["timing.stoppedAgo", now - job.since]
  return null
}

// The theme's named colours from colors.toml (`green = "#9ece6a"`), so the
// panel can colour states the way the theme does. Only plain hex values.
var THEME_COLORS = ["red", "yellow", "orange", "green", "cyan", "blue", "magenta"]

function parseThemeColors(text) {
  var out = {}
  var lines = String(text || "").slice(0, 65536).split("\n")
  for (var i = 0; i < lines.length; i++) {
    var m = /^\s*([a-z_]+)\s*=\s*"(#[0-9A-Fa-f]{6})"\s*$/.exec(lines[i])
    if (m && THEME_COLORS.indexOf(m[1]) !== -1) out[m[1]] = m[2]
  }
  return out
}

// A journal line in `journalctl -o short --no-hostname` layout, split for
// colouring: "Dec 14 18:42:19 python3[42]: Updated" -> time, ident, message,
// and how alarming the message sounds.
function logParts(line) {
  var text = String(line || "")
  var m = /^([A-Z][a-z]{2} [ 0-9]\d \d\d:\d\d:\d\d) ([^:\s]+?(?:\[\d+\])?): ?(.*)$/.exec(text)
  var parts = m ? { time: m[1].slice(7), ident: m[2].replace(/\[\d+\]$/, ""), message: m[3] } : { time: "", ident: "", message: text }
  parts.level = logLevel(parts.message, parts.ident)
  return parts
}

function logLevel(message, ident) {
  var s = String(message)
  if (/\b(error|errors|failed|failure|fatal|denied|traceback|exception|panic|segfault|refused|cannot|can't)\b/i.test(s)) return "error"
  if (/\b(warn|warning|deprecated|timeout|timed out|retry|retrying)\b/i.test(s)) return "warning"
  if (ident === "systemd" && /^(Started|Finished|Reloaded)\b/.test(s)) return "good"
  if (ident === "systemd") return "quiet"
  return "normal"
}

// One line of `systemctl cat`, split for colouring.
function unitFileLine(line) {
  var text = String(line || "")
  if (/^\s*[#;]/.test(text)) return { kind: "comment", key: "", value: text }
  if (/^\s*\[[^\]]+\]\s*$/.test(text)) return { kind: "section", key: "", value: text }
  var m = /^([A-Za-z0-9_-]+)(=)(.*)$/.exec(text)
  if (m) return { kind: "pair", key: m[1] + "=", value: m[3] }
  return { kind: "text", key: "", value: text }
}

function countState(groups, states) {
  var n = 0
  for (var i = 0; i < groups.length; i++)
    for (var j = 0; j < groups[i].jobs.length; j++) if (states.indexOf(groups[i].jobs[j].state) !== -1) n++
  return n
}
