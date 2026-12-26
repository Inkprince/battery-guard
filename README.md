<p align="center">
  <img src="docs/icon.png" width="128" alt="Battery Guard icon">
</p>

<h1 align="center">Battery Guard</h1>

<p align="center">
  A macOS app that helps your MacBook battery last longer by shutting the Mac down cleanly
  at 20%, or any level you choose, before the battery runs too low. It also shows what uses your
  memory, SSD and battery in the background, and stops what you don't need.
</p>

<p align="center">
  <a href="https://github.com/Inkprince/battery-guard/releases/latest">Download</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#how-it-works">How it works</a>
</p>

![Dashboard](docs/screenshots/dashboard.png)

## Why

Lithium-ion batteries wear faster when they're regularly run down close to empty. Not letting a
MacBook drop below about 20% is one of the simplest ways to keep its battery healthy for longer,
but macOS won't do that for you. It only shuts down on its own when the battery is nearly dead.

Battery Guard shuts your Mac down cleanly at the level you choose: 20% by default, or anywhere
from 5% to 50%. You get a countdown first so you can plug in instead, and the Dashboard shows
the battery's capacity and cycle count so you can see how it holds up over time. Your apps are asked
to quit before the shutdown, so you get the chance to save.

## Features

- **Shutdown at your level.** Choose any threshold from 5% to 50%. It only applies while the Mac
  runs on battery.
- **Warning countdown.** A floating panel appears over every window with a timer
  (15 s to 5 min). Plug in the charger and the shutdown is cancelled.
- **Safe landing.** Apps are asked to quit first, so they can save or ask about unsaved work. If one
  stays open, the Mac sleeps instead of shutting down. Sleep keeps the work in memory.
- **Pick up where you left off.** Open apps, running containers and dev servers are remembered before
  the shutdown. One click on the Dashboard brings them back.
- **Weak chargers.** Warns you when the charger can't keep up, and protects the battery when it runs
  down while plugged in.
- **Snooze.** Skip shutdowns for 10 minutes or an hour when you know what you're doing.
- **Keeps working when the app is closed.** The shutdown is handled by a small launchd job, so it
  still protects you if you quit the app.
- **Battery health.** Capacity against design capacity, cycle count, and voltage, read straight
  from the battery controller.
- **Health over time.** A daily reading, a chart, and a one-page PDF report without your name or
  serial number.
- **Activity log.** Every warning, cancelled shutdown, and shutdown, with timestamps.
- **Export activity.** Save the latest 200 displayed events as a CSV from the Activity page,
  with UTC timestamps, event types, and messages, newest first.
- **Script before shutdown.** Run your own script first, for example to stop containers.
- **Menu bar control.** Battery level, protection status, and the threshold slider in one click.
- **Open at login.**
- **Automatic updates.** New releases download in the background and install the next time you
  restart the app. No need to delete it and download it again.

### Power

- **Last until.** Pick a time, and see whether the battery gets there, what the Mac may use until then,
  and how many minutes you gain by stopping each app.
- **Ready to unplug.** Set **Power → Last until** while plugged in. The Power page and menu bar
  show when you can unplug and roughly how much charge you'll have then. If your smart plug
  would switch off too soon, you'll see a warning.
- **Jobs.** `bguard run` tells long work to save and stop before the battery runs low. See
  [Jobs that survive a low battery](#jobs-that-survive-a-low-battery).
- **While it slept.** How much battery each sleep cost, and what kept waking the Mac.
- **Smart plug.** Runs two of your Apple Shortcuts to switch the charger's plug on and off at levels
  you choose.

### Resources

![Resources](docs/screenshots/resources.png)

- **Swap written today.** When memory is full, macOS moves it to the SSD. Battery Guard counts how
  much, and warns you when it writes 2 GB or more within 10 minutes.
- **Idle developer services.** Finds model servers (MLX, llama.cpp, Ollama, vLLM), Docker, dev
  servers and `adb`, shows how long each has been idle, and can stop them after 15 minutes to 2 hours.
- **Slow down on battery.** Limits the CPU and disk use of apps you choose while they are in the
  background and the Mac is unplugged.
- **Sleep blockers.** Shows what keeps the Mac awake and for how long, and releases `caffeinate`.
- **Apps by memory, CPU and disk writes**, with all of an app's processes added up.

Nothing is stopped or slowed down automatically until you turn it on for that service or app.

| Countdown | Menu bar |
| --- | --- |
| ![Countdown panel](docs/screenshots/countdown.png) | ![Menu bar panel](docs/screenshots/menubar.png) |

![Settings](docs/screenshots/settings.png)

## Requirements

- macOS 14 Sonoma or later
- Apple silicon Mac (the build targets `arm64`)

## Install

1. Download `Battery-Guard.zip` from the [latest release](https://github.com/Inkprince/battery-guard/releases/latest)
   and unzip it.
2. Move **Battery Guard.app** to `/Applications`.
3. The app is ad-hoc signed, not notarized, so macOS blocks it the first time. Either right-click
   the app and choose **Open**, or run:

   ```sh
   xattr -dr com.apple.quarantine "/Applications/Battery Guard.app"
   ```

4. Open the app and click **Install helper**. macOS asks for your administrator password once.

### Updates

From version 1.1.0, Battery Guard keeps itself up to date. It checks the
[latest release](https://github.com/Inkprince/battery-guard/releases/latest) when it opens and every
six hours, downloads `Battery-Guard.zip` in the background, and checks the file against the SHA-256
digest GitHub publishes for it, the bundle identifier, and the code signature. When you quit or
restart the app, the new version replaces the old one in place; **Settings → App → Restart now**
does it straight away. If the Mac shuts down first, the update installs the next time the app opens.

This only works when the app is in `/Applications` or `~/Applications` and your account can write
to it. Otherwise the Settings page links to the download. Turn it off with
**Settings → App → Update automatically**. Version 1.0 has no updater, so install 1.1.0 by hand once.

## Jobs that survive a low battery

Open **Power → Jobs → Copy setup command** and paste it in Terminal once. Then start long work like this:

```sh
bguard run --at 25 -- python train.py
bguard run --auto-resume --resume "python train.py --resume last.ckpt" -- python train.py
bguard jobs             # running and paused jobs
bguard resume train.py  # carry on with one (use the name or ID from bguard jobs)
```

When the battery reaches the level, the job gets the same signal as Ctrl-C, so a script that saves on
Ctrl-C needs no changes. Use `--signal USR1` or `--save "command"` if yours works differently. The job
must do the saving: `bguard` starts it again, but can't restore what it did not save. A job that ignores
the signal is never killed. Run `bguard help` for every option.

## Build from source

You need the Xcode command line tools (`xcode-select --install`). There's no Xcode project; the
build script calls `swiftc` directly.

```sh
git clone https://github.com/Inkprince/battery-guard.git
cd battery-guard
./build.sh            # builds "build/Battery Guard.app"
./build.sh --install  # builds and copies it to /Applications
```

`build.sh` compiles the Swift sources, copies the helper scripts into the app bundle, draws the
app icon with `scripts/make-icon.swift`, and ad-hoc signs the result.

## How it works

An ordinary app can't shut the Mac down by itself, so Battery Guard is split in two:

```
┌──────────────────────────┐   settings.conf    ┌──────────────────────────────┐
│  Battery Guard.app       │ ─────────────────▶ │  battery-shutdown.sh (root)  │
│  SwiftUI, runs as you    │                    │  launchd, every 30 seconds   │
│                          │ ◀───────────────── │                              │
│  dashboard, settings,    │   countdown state  │  reads pmset, counts down,   │
│  countdown panel, log    │   + log file       │  runs shutdown -h now        │
└──────────────────────────┘                    └──────────────────────────────┘
```

1. The helper runs every 30 seconds (and when the Mac wakes) and reads the battery with `pmset`.
2. On battery at or below your level, it writes a countdown to a state file and waits for the
   warning time. The app reads that file and shows the countdown panel.
3. Every 2 seconds during the countdown it checks again. Plugging in, snoozing, or turning
   protection off cancels the shutdown.
4. When the countdown ends, it asks the open apps to quit and waits up to the time you set. It does this
   as you, not as root. Terminal windows are left alone, because closing one asks about every running
   command.
5. If every app closed, it runs `shutdown -h now`. That command ends whatever is left without asking. If
   an app is still open, it runs `pmset sleepnow` instead.

A sleeping Mac still uses a little power. macOS also writes memory to the disk when it sleeps, so your
work normally survives even if the battery runs empty.

**Check with the lid closed** (Settings, off by default) is experimental. A sleeping Mac can't check its
battery, so the helper plans a wakeup with `pmset schedule` for when the level could be reached.

If you turned on the before-shutdown script, the helper runs it after the apps have closed and then checks
the battery once more. The script runs as you, not as root, and the shutdown goes ahead when it fails
or passes its time limit.

### When can I unplug?

After a minute of readings on the charger, Battery Guard uses recent power use and the net
charge going into the battery to estimate when you can leave. For example, suppose you have
one hour of usable charge and need to last another 2½ hours. If the battery gains two hours
of use per hour on the charger, you can leave in about 30 minutes. By then you'll have two
hours of charge and two hours left to cover.

The estimate keeps your shutdown level in reserve when protection is enabled, even during
a snooze. It adjusts as your workload and charging speed change. If charging pauses, it
assumes the level will hold. A draining charger or missing power readings can prevent a
forecast. The estimate never changes your smart plug or shutdown settings.

### What Battery Guard remembers

Before a shutdown it saves the open apps, the names of running containers, and the folder and command
of each dev server. For a server it also keeps `PATH` and the virtual environment, but no other
variables, because those can hold passwords. A password typed as part of the command itself is saved
with it. The files are readable only by you and stay on your Mac.

### What Resources can and cannot do

- It reads your own processes and needs no administrator rights. Processes of other users and root
  are not counted.
- A service is idle when it has no incoming connections and uses less than 1% of a CPU core. Docker
  is idle when no container or `docker` command is running. Very short requests between two checks,
  which are a minute apart, can be missed.
- Stopping sends a normal quit request. It never force-quits. A service that something else restarts
  will come back.
- Slowing down uses the macOS background policy, the same as `taskpolicy -b`. It saves power, not
  memory. An app gets full speed back when it is in front, plays audio, is in a call, holds the Mac
  awake, or when you plug in or quit Battery Guard.

The app never runs as root. It installs, updates, stops, and removes the helper through the
standard macOS administrator prompt (`osascript ... with administrator privileges`) and talks to it
only through files.

### Files it creates

| What | Path |
| --- | --- |
| Helper script | `/usr/local/libexec/battery-shutdown.sh` |
| Launch job | `/Library/LaunchDaemons/com.fluxydev.battery-shutdown.plist` |
| Settings | `/Library/Application Support/BatteryGuard/settings.conf` |
| Countdown state | `/var/run/battery-guard.state` |
| Log | `/var/log/battery-shutdown.log` |
| Script before shutdown (optional) | `~/Library/Application Support/BatteryGuard/before-shutdown.sh` |
| Script output | `~/Library/Logs/BatteryGuard-before-shutdown.log` |
| `bguard` command | `~/Library/Application Support/BatteryGuard/bin/bguard` |
| Saved session, jobs and health history | `~/Library/Application Support/BatteryGuard/State` |
| Downloaded update, until it installs | `~/Library/Application Support/BatteryGuard/Update` |

### Project layout

```
Sources/              SwiftUI app
  BatteryGuardApp.swift   app entry point, menu bar item
  BatteryMonitor.swift    live battery readings from IOKit
  GuardController.swift   settings, helper status, install/remove, log parsing
  CountdownPanel.swift    floating warning panel
  PowerModel.swift        rules for chargers, time left, sleep, smart plug and health
  PowerMonitor.swift      applies those rules to this Mac
  Session.swift           remembers, closes and reopens apps and services
  JobModel.swift, Jobs.swift, CommandLineTool.swift  the bguard command
  PowerView.swift, HealthView.swift
  ProcessSampler.swift    reads processes, sockets, swap and sleep blockers
  ResourceModel.swift     rules for grouping, idle services, slowdown and swap warnings
  ResourceMonitor.swift   applies those rules and your choices
  AppIcons.swift          small cached app icons
  ResourcesView.swift, DashboardView.swift, SettingsView.swift, ActivityView.swift, RootView.swift, Theme.swift
  Snapshot.swift          renders every page to PNG (BatteryGuard --snapshot <dir>)
  Updater.swift           checks GitHub releases, downloads, verifies and installs updates
helper/               root launchd job and its install, stop and uninstall scripts
scripts/make-icon.swift draws the app icon
build.sh              builds the .app bundle
```

### Testing the helper safely

Run the helper by hand with a temporary settings file and `DRY_RUN=1`. It goes through the
countdown and logs what it would do without shutting down:

```sh
printf 'enabled=1\nthreshold=50\ngrace=10\nsnooze_until=0\n' > /tmp/bg.conf
BG_CONF=/tmp/bg.conf BG_STATE=/tmp/bg.state DRY_RUN=1 sh helper/battery-shutdown.sh
```

The helper only acts on battery power at or below the threshold (50% is the highest it accepts),
so unplug the charger and test when the battery is at 50% or less.

## Uninstall

In the app, open **Settings → System helper → Remove**, then delete the app. Or by hand:

```sh
sudo sh "/Applications/Battery Guard.app/Contents/Resources/helper/uninstall.sh"
rm -rf "/Applications/Battery Guard.app"
```

## Contributing

Issues and pull requests are welcome. If you change `helper/battery-shutdown.sh`, bump its
`VERSION=` line so the app offers installed users an update.

Run `sh scripts/test-activity-export.sh` to check the activity CSV format and escaping without
installing or running the shutdown helper. Run `sh scripts/test-resources.sh` to check the rules for
idle services, slowdown and swap. It does not stop or slow down anything. Run
`sh scripts/test-updater.sh` to check version comparison, release parsing and the install script
without the network.

Run `sh scripts/test-power.sh` for the power rules, and `sh scripts/test-helper.sh` for the helper. The
helper test uses a made-up battery and stand-ins for `pmset` and `shutdown`, so it never shuts your Mac
down. After `./build.sh`, `sh scripts/test-jobs.sh` runs real jobs against a made-up battery.

### Releasing

Push a tag such as `v1.2.0`. The workflow stamps `1.2.0` into the app's `Info.plist`, builds it and
publishes `Battery-Guard.zip` on the release. Installed copies pick it up on their own. Tags must
be plain numbers (`v1.2.0`, not `v1.2.0-beta`), and each release must have a higher version than the
last, or the updater ignores it.

## License

[MIT](LICENSE)
