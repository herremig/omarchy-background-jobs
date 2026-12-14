"""Regression tests for bin/background-jobs. Run: tests/run.sh

systemctl, journalctl and the notifier are replaced with fakes, so these run
anywhere and never touch the real system.
"""

import importlib.machinery
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp(prefix="background-jobs-test.")
os.environ["HOME"] = TMP
os.environ["BACKGROUND_JOBS_CONFIG"] = os.path.join(TMP, "config.json")
os.environ["BACKGROUND_JOBS_STATE"] = os.path.join(TMP, "state.json")
os.environ["BACKGROUND_JOBS_SYSTEM_DIR"] = os.path.join(TMP, "etc")

loader = importlib.machinery.SourceFileLoader("background_jobs", os.path.join(HERE, "..", "bin", "background-jobs"))
spec = importlib.util.spec_from_loader("background_jobs", loader)
bj = importlib.util.module_from_spec(spec)
loader.exec_module(bj)

USER_DIR = os.path.join(TMP, ".config/systemd/user")


def unit(id, **props):
    base = {"Id": id, "LoadState": "loaded", "ActiveState": "inactive", "SubState": "dead", "Description": id,
            "FragmentPath": "/usr/lib/systemd/user/" + id, "Transient": "no", "UnitFileState": "static",
            "Triggers": "", "Result": "success"}
    base.update(props)
    return base


class Fake:
    """Stands in for bj.run: answers systemctl from a table, records the rest."""

    def __init__(self, user=None, system=None):
        self.units = {"user": {u["Id"]: u for u in (user or [])}, "system": {u["Id"]: u for u in (system or [])}}
        self.calls = []

    def __call__(self, cmd, timeout=10, cap=0):
        self.calls.append(cmd)
        if cmd[0] != "systemctl":
            return 0, "", ""
        scope = "user" if cmd[1:2] == ["--user"] else "system"
        args = cmd[2:] if scope == "user" else cmd[1:]
        if args[0] == "list-units":
            return 0, json.dumps([{"unit": u} for u in self.units[scope]]), ""
        if args[0] == "show":
            names = args[args.index("--") + 1:]
            blocks = []
            for name in names:
                props = self.units[scope].get(name) or unit(name, LoadState="not-found", FragmentPath="")
                blocks.append("\n".join("%s=%s" % kv for kv in props.items()))
            return 0, "\n\n".join(blocks) + "\n", ""
        return 0, "", ""

    def notifications(self):
        return [c for c in self.calls if c[0] == "omarchy-notification-send"]


def capture(fn, *args):
    buf = io.StringIO()
    code = 0
    with redirect_stdout(buf):
        try:
            fn(*args)
        except SystemExit as exit:
            code = exit.code or 0
    return code, json.loads(buf.getvalue())


class Base(unittest.TestCase):
    def setUp(self):
        for path in (os.environ["BACKGROUND_JOBS_CONFIG"], os.environ["BACKGROUND_JOBS_STATE"]):
            if os.path.exists(path):
                os.remove(path)
        os.makedirs(USER_DIR, exist_ok=True)
        os.makedirs(bj.SYSTEM_DIR, exist_ok=True)

    def use(self, fake):
        bj.run = fake
        return fake


class Classification(Base):
    def test_user_units(self):
        mine = lambda u, **p: bj.origin("user", u, unit(u, **p))
        self.assertEqual(mine("superwhisper.service"), "package")
        self.assertEqual(mine("backup.service", FragmentPath=USER_DIR + "/backup.service"), "custom")
        self.assertIsNone(mine("pipewire.service"))
        self.assertIsNone(mine("xdg-desktop-portal.service"))
        self.assertIsNone(mine("app-foo@autostart.service"))
        # Transient: yours from systemd-run, not when D-Bus started a portal.
        self.assertEqual(mine("run-u42.service", Transient="yes"), "transient")
        self.assertIsNone(mine("dbus-:1.35-org.a11y.atspi.Registry@0.service", Transient="yes"))

    def test_system_units(self):
        etc = bj.SYSTEM_DIR + "/"
        mine = lambda u, **p: bj.origin("system", u, unit(u, **p))
        self.assertEqual(mine("ufw.service", FragmentPath=etc + "ufw.service"), "custom")
        self.assertIsNone(mine("systemd-user-sessions.service", FragmentPath=etc + "systemd-user-sessions.service"))
        self.assertIsNone(mine("plymouth-halt.service", FragmentPath=etc + "plymouth-halt.service"))
        self.assertIsNone(mine("sshd.service", FragmentPath="/usr/lib/systemd/system/sshd.service"))

    def test_names(self):
        self.assertEqual(bj.display_name("app-remmina\\x2dapplet@autostart.service"), "app-remmina-applet@autostart")
        self.assertEqual(bj.display_name("backup.timer"), "backup")
        argv = "{ path=/usr/bin/x ; argv[]=/usr/bin/x --flag a b ; ignore_errors=no ; start_time=[n/a] }"
        self.assertEqual(bj.argv_of(argv), "/usr/bin/x --flag a b")


class Listing(Base):
    def fake(self):
        return self.use(Fake(
            user=[
                unit("backup.timer", ActiveState="active", SubState="waiting", Triggers="backup.service",
                     FragmentPath=USER_DIR + "/backup.timer", NextElapseUSecRealtime="@2000000000"),
                unit("backup.service", ActiveState="failed", FragmentPath=USER_DIR + "/backup.service"),
                unit("superwhisper.service", ActiveState="active", SubState="running"),
                unit("pipewire.service", ActiveState="active", SubState="running"),
                unit("<img src=x>.service", ActiveState="failed", Description="<b>bold</b>"),
            ],
            system=[unit("sshd.service", FragmentPath="/usr/lib/systemd/system/sshd.service")],
        ))

    def test_groups_fold_and_filter(self):
        self.fake()
        mine, rest = bj.collect(bj.load_config())
        keys = {j["key"] for j in mine}
        # The timer's service rides on the timer's row; the timer shows its failure.
        self.assertNotIn("user:backup.service", keys)
        timer = next(j for j in mine if j["unit"] == "backup.timer")
        self.assertEqual((timer["state"], timer["service"], timer["nextRun"]), ("failed", "backup.service", 2000000000))
        self.assertIn("user:superwhisper.service", keys)
        self.assertNotIn("user:pipewire.service", keys)
        self.assertIn("user:pipewire.service", {j["key"] for j in rest})
        self.assertIn("system:sshd.service", {j["key"] for j in rest})

    def test_markup_is_data(self):
        # Unit names can't hold "<", but descriptions can: they pass through
        # as text for the panel to show plainly.
        self.use(Fake(user=[unit("weird.service", Description="<img src='https://example.invalid/t'>")]))
        mine, _ = bj.collect(bj.load_config())
        self.assertEqual(mine[0]["description"], "<img src='https://example.invalid/t'>")
        self.assertFalse(bj.UNIT_RE.match("<img src=x>.service"))

    def test_pin_and_hide(self):
        self.fake()
        capture(bj.edit_config, "pin", "user", "pipewire.service")
        capture(bj.edit_config, "hide", "user", "superwhisper.service")
        mine, rest = bj.collect(bj.load_config())
        self.assertIn("user:pipewire.service", {j["key"] for j in mine})
        hidden = next(j for j in rest if j["key"] == "user:superwhisper.service")
        self.assertTrue(hidden["hidden"])
        # Pinning a hidden job brings it back.
        capture(bj.edit_config, "pin", "user", "superwhisper.service")
        self.assertNotIn("user:superwhisper.service", bj.load_config()["hidden"])


class Notes(Base):
    def test_note_is_cleaned_and_bounded(self):
        code, result = capture(bj.edit_config, "note", "user", "a.service", "  keeps <b>tags</b>\x1b[31m\x07 as   text " + "x" * 500)
        self.assertEqual(code, 0)
        note = bj.load_config()["notes"]["user:a.service"]
        self.assertTrue(note.startswith("keeps <b>tags</b> as text "))
        self.assertLessEqual(len(note), bj.NOTE_MAX)
        self.assertNotIn("\x07", note)
        capture(bj.edit_config, "note", "user", "a.service", "")
        self.assertNotIn("user:a.service", bj.load_config()["notes"])

    def test_bad_config_is_ignored(self):
        with open(bj.CONFIG, "w") as f:
            f.write('{"notes": {"user:../../x": "no", "user:ok.service": "yes"}, "pinned": "nope", "hidden": [1, "bad"]}')
        cfg = bj.load_config()
        self.assertEqual(cfg, {"notes": {"user:ok.service": "yes"}, "pinned": [], "hidden": []})


class Targets(Base):
    def test_rejects_bad_targets(self):
        self.use(Fake())
        for scope, name, verb in [("user", "a;rm -rf ~.service", "start"), ("user", "foo@.service", "start"),
                                  ("root", "a.service", "start"), ("user", "a.socket", "start"),
                                  ("user", "a.service", "kill"), ("user", "a.service", "run")]:
            code, result = capture(bj.action, scope, name, verb)
            self.assertNotEqual(code, 0, (scope, name, verb))
            self.assertFalse(result["ok"])

    def test_actions_call_systemctl_with_argv(self):
        fake = self.use(Fake(user=[unit("backup.timer", Triggers="backup.service")]))
        capture(bj.action, "user", "backup.timer", "run")
        capture(bj.action, "system", "ufw.service", "enable")
        self.assertIn(["systemctl", "--user", "start", "--no-block", "--", "backup.service"], fake.calls)
        self.assertIn(["systemctl", "enable", "--", "ufw.service"], fake.calls)


class Notify(Base):
    def job(self, key, failed=True):
        return {"key": key, "name": key.split(":", 1)[1].rsplit(".", 1)[0], "failed": failed}

    def test_once_per_failure_and_escaped(self):
        fake = self.use(Fake())
        bj.notify_failures([self.job("user:a&b.service")])
        bj.notify_failures([self.job("user:a&b.service")])
        sent = fake.notifications()
        self.assertEqual(len(sent), 1)
        self.assertIn("a&amp;b stopped with an error.", sent[0])
        # Recovered, then failed again: announced again.
        bj.notify_failures([])
        bj.notify_failures([self.job("user:a&b.service")])
        self.assertEqual(len(fake.notifications()), 2)

    def test_many_failures_are_summed_up(self):
        fake = self.use(Fake())
        bj.notify_failures([self.job("user:j%d.service" % i) for i in range(8)])
        sent = fake.notifications()
        self.assertEqual(len(sent), 6)
        self.assertIn("3 more of your jobs failed.", sent[-1])


if __name__ == "__main__":
    unittest.main(verbosity=1)
