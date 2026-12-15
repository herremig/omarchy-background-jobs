# Background Jobs

**Your own background jobs in the Omarchy bar.** See the systemd services,
timers and one-off jobs you added, what each one is for, and whether they're
running, without the forty-odd units the desktop itself runs on.

![Background Jobs: your services, timers, system units and one-off jobs](preview.png)

Most `systemctl --user` widgets list everything: PipeWire, portals, gvfs,
D-Bus, the keyring... and your own jobs get lost among them. Background Jobs
leaves the desktop's plumbing out and shows the jobs that are yours:

- **One-off jobs:** what you started with `systemd-run`, while it runs.
- **Services:** your `systemctl --user` services, from your own unit files
  and from the apps you installed.
- **Timers:** when each one last ran and when it runs next. The service a
  timer starts is shown on the timer's row.
- **System:** system services and timers you added in `/etc/systemd/system`.

Pin any job from **Show everything** to keep it with yours, or hide one you
don't care about.

## Colours

The panel takes its colours from your current Omarchy theme, so it changes
when the theme does: green while running, blue when scheduled, yellow while
starting or stopping, red when failed. Each group has its own colour too, and
log lines that sound like errors or warnings are red or yellow. If a theme
doesn't define one of these colours, the panel uses the theme's accent
instead. The bar icon stays monochrome like the rest of the bar, and turns
urgent only when something failed.

## What each job is for

Every job shows its systemd description, and you can add a note of your own,
such as "nightly copy of new photos to the NAS". The note appears in the list
in place of the description.

## Details

Click a job, or pick it with the arrow keys and press Enter, to see:

- its status, uptime, PID, last exit code and restarts, and for timers the
  last and next run
- memory, CPU time, processes and GPU memory (from DRM fdinfo, so AMD, Intel
  and NVIDIA's open driver report it)
- the command it runs and its unit file, with any overrides
- its recent log lines, refreshed live

and to **start, stop or restart** it, **run a timer now**, turn **start at
login** (or at boot) on or off, **follow its logs** in a terminal, or open its
**unit file** in your editor. System jobs ask for your password through the
usual polkit prompt.

## When something fails

The bar icon is a quiet cog while your jobs are fine. When one fails it turns
red with the number of failed jobs, and you get one desktop notification per
failure. If the same job recovers and fails again, it notifies again. It checks
once a minute while the panel is closed (`checkIntervalSec`), and every few
seconds while it's open.

## Install

```bash
omarchy plugin add https://github.com/herremig/omarchy-background-jobs.git --enable
omarchy bar put herremig.background-jobs --section right
```

Needs `python3` (standard library only) and systemd. Optional: `node` to run
the tests.

## Uninstall

```bash
omarchy plugin remove herremig.background-jobs
rm -f ~/.config/omarchy/background-jobs.json   # your notes, pins and hidden jobs
```

The list of failures already announced is in `$XDG_RUNTIME_DIR` and goes
away at the next reboot. Your systemd jobs themselves are never touched.

## Keys

| In the list | |
| --- | --- |
| ↑ ↓ / j k | choose a job |
| Enter / → | details |
| p | pin / unpin |
| x | hide / unhide |
| a | show everything |
| r | refresh |
| Esc | close |

| In a job's details | |
| --- | --- |
| Esc / ← | back to the list |
| s | start / stop |
| r | restart |
| t | run a timer now |
| l | follow logs in a terminal |
| u | open the unit file |
| i | edit the note (Enter saves, Esc cancels) |
| p / x | pin / hide |

`omarchy-shell herremig.background-jobs details user:foo.service` opens a
job's details from a script or keybinding, and `… failed` prints how many of
your jobs have failed.

## Which jobs count as yours

| Scope | Shown | Left out |
| --- | --- | --- |
| user | every service and timer, wherever its unit file lives | the desktop's plumbing: PipeWire, WirePlumber, portals (`xdg-*`), D-Bus, gvfs, at-spi, dconf, keyring and GnuPG agents, `systemd-*`, Wayland session units, app autostart units |
| system | units whose file is in `/etc/systemd/system` | `systemd-*`, Plymouth, getty, D-Bus aliases |
| both | transient units (`systemd-run`) | transient units D-Bus starts (portals and the like) |

The lists are `PLUMBING_USER` and `PLUMBING_SYSTEM` in
[`bin/background-jobs`](bin/background-jobs). Pinning or hiding a job
overrides them.

## Settings and files

- Bar settings: `notifyOnFailure` (on) and `checkIntervalSec` (60), in the
  widget's entry in `~/.config/omarchy/shell.json`.
- Your notes, pins and hidden jobs: `~/.config/omarchy/background-jobs.json`.
- Failures already announced: `$XDG_RUNTIME_DIR/herremig.background-jobs.failed.json`,
  which is cleared on reboot.

## How it works

`Panel.qml` draws the panel; `bin/background-jobs` does the systemd side and
returns JSON:

```bash
bin/background-jobs list [--notify]
bin/background-jobs details user superwhisper.service
bin/background-jobs action user backup.timer run
bin/background-jobs note user backup.timer "Nightly copy of new photos"
bin/background-jobs pin|unpin|hide|unhide system ufw.service
```

The panel runs it with fixed arguments, never through a shell. Unit names
are checked against systemd's naming rules before anything runs. Everything
it shows (names, descriptions, notes, logs, unit files) is drawn as plain
text, and a job's name is escaped before it goes into a notification. It
makes no network requests.

## Tests

```bash
tests/run.sh
```

## License

MIT
