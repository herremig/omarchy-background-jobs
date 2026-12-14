// Tests for Model.js. Run: tests/run.sh (or node --test tests/)
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

const source = readFileSync(new URL("../Model.js", import.meta.url), "utf8").replace(/^\.pragma library\s*$/m, "")
const M = new Function(source + "\nreturn { parseList, parseDetails, flatten, jobAt, jobCount, span, spanText, bytes, tone, timing, isActive, parseThemeColors, logParts, unitFileLine, countState }")()

const job = (over = {}) => ({ scope: "user", unit: "a.service", kind: "service", name: "a", state: "running", ...over })

test("parseList keeps valid jobs and drops malformed ones", () => {
  const data = M.parseList(JSON.stringify({
    ok: true, failedCount: 1, runningCount: "2",
    groups: [
      { id: "services", jobs: [job(), job({ unit: "x; rm -rf ~" }), job({ scope: "root" }), null, "junk"] },
      { id: "evil", jobs: [job()] },
      { id: "timers", jobs: [] },
    ],
    others: [job({ unit: "pipewire.service", hidden: true })],
  }))
  assert.equal(data.groups.length, 1)
  assert.equal(data.groups[0].jobs.length, 1)
  assert.equal(data.groups[0].jobs[0].key, "user:a.service")
  assert.equal(data.others[0].hidden, true)
  assert.equal(data.runningCount, 2)
  assert.equal(M.parseList("not json"), null)
  assert.equal(M.parseList(JSON.stringify({ ok: false })), null)
})

test("markup-shaped text is kept as data, bounded", () => {
  const evil = "<img src=\"https://example.invalid/tracker\">"
  const data = M.parseList(JSON.stringify({ ok: true, groups: [{ id: "services", jobs: [job({ note: evil + "x".repeat(400), description: evil })] }] }))
  const j = data.groups[0].jobs[0]
  assert.equal(j.description, evil)
  assert.equal(j.note.length, 300)
})

test("parseDetails bounds logs and numbers", () => {
  const d = M.parseDetails(JSON.stringify({ ok: true, ...job(), logs: Array.from({ length: 100 }, (_, i) => "line " + i), memory: "lots", pid: 42 }))
  assert.equal(d.logs.length, 60)
  assert.equal(d.logs[59], "line 99")
  assert.equal(d.memory, -1)
  assert.equal(d.pid, 42)
})

test("flatten numbers jobs across groups for the cursor", () => {
  const groups = [{ id: "services", jobs: [job(), job({ unit: "b.service" })] }, { id: "timers", jobs: [job({ unit: "c.timer" })] }]
  const rows = M.flatten(groups, [job({ unit: "d.service" })])
  assert.equal(rows.length, 7)
  assert.equal(M.jobCount(rows), 4)
  assert.equal(M.jobAt(rows, 2).unit, "c.timer")
  assert.equal(M.jobAt(rows, 3).unit, "d.service")
  assert.equal(M.jobAt(rows, 9), null)
})

test("spans, bytes, tones and timing", () => {
  assert.deepEqual(M.span(59), { unit: "s", n: 59 })
  assert.deepEqual(M.span(3599), { unit: "m", n: 59 })
  assert.deepEqual(M.span(7200), { unit: "h", n: 2 })
  assert.deepEqual(M.span(3 * 86400), { unit: "d", n: 3 })
  const tn = (key, n) => ({ "unit.h": "%1 h" })[key] || key
  assert.equal(M.spanText(7200, tn, n => String(n)), "2 h")
  assert.equal(M.bytes(1536, (n, d) => n.toFixed(d)), "1.5 KiB")
  assert.equal(M.bytes(-1, String), "")
  assert.equal(M.tone("failed"), "failed")
  assert.equal(M.tone("stopped"), "idle")
  assert.deepEqual(M.timing({ kind: "timer", state: "scheduled", nextRun: 1100 }, 1000), ["timing.next", 100])
  assert.deepEqual(M.timing({ kind: "service", state: "running", since: 400 }, 1000), ["timing.for", 600])
  assert.equal(M.timing({ kind: "service", state: "stopped", since: 0 }, 1000), null)
})

test("theme colours: only known names with plain hex values", () => {
  const c = M.parseThemeColors('green = "#9ece6a"\nred="#f7768e"\nblue = "url(x)"\nevil = "#000000"\nyellow = "#e0af68" # note')
  assert.deepEqual(c, { green: "#9ece6a", red: "#f7768e" })
})

test("log lines split into time, ident and level", () => {
  const p = M.logParts("Dec 14 18:42:19 python3[442197]: Traceback (most recent call last):")
  assert.deepEqual([p.time, p.ident, p.level], ["18:42:19", "python3", "error"])
  assert.equal(M.logParts("Dec  4 08:00:01 systemd[1]: Started Backup.").level, "good")
  assert.equal(M.logParts("Dec 14 18:00:00 app[1]: warning: disk nearly full").level, "warning")
  const odd = M.logParts("<b>not a journal line</b>")
  assert.deepEqual([odd.time, odd.message, odd.level], ["", "<b>not a journal line</b>", "normal"])
})

test("unit file lines", () => {
  assert.equal(M.unitFileLine("# /etc/x.service").kind, "comment")
  assert.equal(M.unitFileLine("[Service]").kind, "section")
  assert.deepEqual(M.unitFileLine("ExecStart=/usr/bin/x --a=b"), { kind: "pair", key: "ExecStart=", value: "/usr/bin/x --a=b" })
  assert.equal(M.countState([{ jobs: [{ state: "running" }, { state: "failed" }, { state: "starting" }] }], ["running", "starting"]), 2)
})
