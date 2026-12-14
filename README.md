# PulseBar

A macOS menu bar system monitor and gentle optimizer for Apple Silicon Macs (macOS 14+).

PulseBar shows CPU, memory, swap and disk at a glance in the menu bar, explains *why* the machine feels slow,
and offers a small set of honest, mostly reversible fixes.

## What it does

- **Menu bar widget** — memory-pressure dot, CPU %, RAM %, swap used, disk % (choose and reorder in Settings).
  A small bolt appears while PulseBar is holding any process throttled or frozen.
- **Dashboard popover** — health score, recommendations with one-click fixes, per-core CPU (performance vs
  efficiency cores), memory breakdown as in Activity Monitor, swap activity, storage, and the top processes by
  memory / CPU / swapped memory, with helpers rolled up under their app.
- **Reversible process control** — *Throttle* moves a process to the efficiency cores at low I/O priority;
  *Freeze* pauses it (SIGSTOP). Both are undone with one click, automatically when no longer needed, and always
  when PulseBar quits.
- **Quit & Relaunch** — the only real way to get an app's swapped memory back.
- **Storage cleaner** — scans app caches, logs, Xcode derived data / device support, simulator and developer
  tool caches and the Trash; shows exactly what would be deleted and asks before deleting.
- **Modes** — *Monitor* (never acts), *Balanced* (automatic throttling only), *Aggressive* (lower thresholds,
  and freezing of apps you explicitly allow while memory pressure is high).

## What macOS memory "optimization" can and cannot do

Being straight about this is the point of the app:

- **Free RAM is not the goal.** macOS deliberately fills RAM with file cache and compresses idle memory.
  "Used" memory being high is normal; **memory pressure** (the dot) is what tells you whether there is a problem.
- **Nobody can "defragment" or "free" another app's memory from outside.** Tools that claim to do so allocate
  a lot of memory to force the system to compress and swap — which makes things slower. PulseBar does not do this.
- **Swap is only released when the app that owns it quits** (or touches the pages again). That is why PulseBar
  points at the apps holding the most non-resident memory and offers *Quit & Relaunch* instead of a magic button.
- **`purge` ("Free file cache") rarely helps.** It drops the file cache, which macOS would have handed back
  instantly anyway, and the next file reads are slower. It is available (behind an administrator prompt), not
  recommended as a habit.
- **Throttling does not free memory.** It stops a background process from competing for the performance cores
  and from heating the machine; the work still happens, just slower.
- **Freezing does not free memory either**, but a frozen app stops touching its pages, so the system can
  compress and swap them out without them bouncing straight back.
- "Swapped" in the process list is `footprint − resident`: memory that is compressed *or* swapped. macOS does
  not expose a per-process split.

## Build and run

Requirements: Xcode command line tools with Swift 6 (the package builds in Swift 5 language mode). No Xcode project.

```sh
Scripts/build_app.sh            # release build -> build/PulseBar.app (ad-hoc signed)
open build/PulseBar.app
Scripts/install.sh              # optional: copies the app to ~/Applications
```

UI-only build with a mock engine (no real sampling, every action simulated):

```sh
PULSE_ONLY=app swift build --scratch-path .build-app
PULSE_ONLY=app SCRATCH=.build-app Scripts/build_app.sh
```

Launch arguments (for development):

| Argument | Effect |
| --- | --- |
| `--open-popover` | Opens the dashboard at launch. |
| `--open-settings` | Opens the settings window at launch. |
| `--snapshot <dir>` | Renders dashboard, cleaner, settings and the status item to PNGs (light + dark) with live system data and exits. Inert: no process is touched, no settings are saved, and the crash-recovery journal of a running PulseBar is left alone. The dashboard is rendered in Monitor mode. |
| `--monitor-only` | Forces Monitor mode and turns automatic cleaning off for this run only; the stored mode is not changed. |
| `--no-notifications` | Never posts notifications or asks for permission. |
| `--verbose` | Logs the status item's frame once after launch. |

Run from the `.app` bundle for notifications and *Launch at login*; a bare `swift run` executable has no bundle
identifier, so both are disabled there.

## Safety model

- **Reversible by default.** Automatic actions are limited to throttling (Balanced) and, in Aggressive mode,
  freezing apps you listed. PulseBar never quits or kills anything on its own.
- **Never the frontmost app, never protected names.** Anything in *Settings → Never Touch* is left alone, and
  a process you manually restore is not touched again.
- **Restore on quit.** Quitting PulseBar — from the menu, with ⌘Q, or with `kill <pid>` (SIGTERM / SIGINT /
  SIGHUP) — un-throttles and thaws everything first.
- **Crash recovery.** Before it throttles or freezes anything the engine records the process (pid + start
  time) in a journal at `~/Library/Application Support/PulseBar/interventions.json`. If PulseBar dies without
  cleaning up (crash, `kill -9`), the next launch resumes and un-throttles whatever is still listed there.
  Until PulseBar is started again, a process it had frozen stays paused — `kill -CONT <pid>` resumes it by hand.
- **Identity checks.** Processes are tracked by pid *and* start time, so a recycled pid is never acted on.
- **Only your processes.** macOS does not let an unprivileged app measure or control processes of root or
  other users, so the process list ranks only your own; system processes (WindowServer, kernel_task, daemons)
  are not listed. PulseBar's own row has no actions.
- **Confirmation for anything irreversible.** Quit, Quit & Relaunch, Force Quit, purge and every deletion ask
  first and name what is affected. Quit is always a polite request: if the app is waiting on a "save changes?"
  dialog nothing is forced. The cleaner leaves items of running apps unchecked.
- **Deleting is opt-in.** Automatic cache cleaning is off by default.
- **No helper tool, no kernel extension, no root.** The one privileged action (`purge`) goes through the
  standard macOS administrator prompt each time.

## Settings reference

| Setting | Default | Meaning |
| --- | --- | --- |
| Mode | Balanced | Monitor: never act. Balanced: automatic throttling. Aggressive: lower thresholds + freezing of allowed apps. |
| Sample every | 2 s | How often the system is sampled (1–10 s). Longer = even less overhead. |
| Notifications | On | Pressure rising, new critical recommendation, automatic action. At most one per kind per 10 minutes. |
| Launch at login | Off | Registers the app with `SMAppService`. Needs the `.app` bundle. |
| Throttle sustained background CPU hogs | On | Enables automatic throttling. |
| CPU threshold | 80 % | Of one core. A background process above this for the sustain time is throttled. |
| Sustained for | 30 s | How long it must stay above the threshold. |
| Flag apps using more than | 1.5 GB | Memory footprint above which an app is called out in recommendations. |
| Apps that may be frozen | none | Bundle ids PulseBar may pause in Aggressive mode while memory pressure is high. |
| Free file cache (admin)… | — | Runs `/usr/sbin/purge` after an administrator prompt. |
| Warn when free space is below | 10 % | Low-disk warning threshold (also the trigger for automatic cleaning). |
| Automatically clean caches | Off | Deletes old caches without asking when disk space is low. Items of running apps are skipped. |
| Only items untouched for | 7 days | Minimum age for automatic cleaning. |
| Menu bar | dot, CPU, RAM, swap | Which metrics appear in the menu bar, and in which order. |
| Never Touch | empty | Process names or bundle ids that are never throttled or frozen automatically. |

## Project layout

```
Sources/OptimizerCore     shared models and protocols (the contract)
Sources/SystemMetrics     Mach / sysctl / libproc sampler
Sources/OptimizerEngine   policy, action executor, storage cleaner, settings store, engine
Sources/PulseBar          menu bar app (AppKit shell + SwiftUI dashboard); talks only to OptimizerEngineProtocol
Scripts/                  build_app.sh, install.sh, make_icon.swift
Resources/                Info.plist, AppIcon.icns (generated)
```

PulseBar keeps its own footprint small: the UI has no timers of its own (it redraws when the engine delivers a
sample), the status item is redrawn only when the text it shows changes, and the SwiftUI dashboard is only fed
while the popover is open. Measured on an 8-core Apple Silicon Mac with ~650 processes at the default 2 s
interval (release build): about 1 % of one core and ~20 MB resident with the popover closed — nearly all of it
the sampling itself — and under 2 % / ~50 MB with the popover open. A longer sample interval lowers it further.
