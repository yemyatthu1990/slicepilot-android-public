# Running the iOS app on this Linux box (x86Sim)

SlicePilot's SwiftUI app is verified by running it in a real iOS simulator, under
[x86Sim](https://github.com/x86sim/x86sim) on WSL2 — no Mac involved. This file is the recipe that
actually worked here, including the two workarounds this box needs.

Status: SlicePilot.app installs, launches and renders on a booted iPhone 17 Pro / iOS 27.2.
Verified screens so far - Home on 2026-11-27 (`screenshots/simulator-slicepilot-home-2026-11-27.png`,
with the iOS home screen in `screenshots/simulator-ios272-homescreen-2026-11-27.png`), Home + the
ported Browse tab on 2026-11-28 (`screenshots/simulator-slicepilot-home-2026-11-28.png`,
`screenshots/simulator-slicepilot-browse-2026-11-28.png`), and the ported Print setup tab + Advanced
settings sheet on 2026-12-01 (`screenshots/simulator-slicepilot-print-setup-2026-12-01.png`,
`screenshots/simulator-slicepilot-advanced-settings-2026-12-01.png`). That is a **simulator run**,
not a physical iPhone, and not a store build.

## What is installed

| piece | path / version |
|---|---|
| x86Sim AppImage | `~/.local/bin/x86sim-0.7.3-x86_64.AppImage` |
| app tree (per version) | `~/.local/share/x86sim/app/0.7.3` |
| iOS runtime | `ios-27.2-24B8117-arm64` (`~/.local/share/x86sim/runtimes/`) |
| devices | `~/.local/share/x86sim/var/device-a64-*` (`work` = iPhone 17 Pro) |
| scratch (prefixes, JIT cache) | `~/.cache/x86sim/` |

Nothing outside `$HOME` is needed, and there is no token or secret in this flow.

## 1. One-time: make sure the device prefix has a Darling skeleton

Each device gets a Darling container prefix at `~/.cache/x86sim/a64prefix-<name>/`. If that
directory is a **bare skeleton** — only `Applications Library System Users Volumes private usr var`,
with no `bin/ sbin/ usr/libexec/ proc/ Network/` — the container's `launchd` has nothing to exec,
`shellspawn` never starts, and every boot dies with:

```
Error connecting to shellspawn in the container (<prefix>/var/run/shellspawn.sock): No such file or directory
```

Check with:

```sh
ls ~/.cache/x86sim/a64prefix-work          # expect bin sbin usr proc Network Developer ... too
ls ~/.cache/x86sim/a64prefix-work/var/run/shellspawn.sock   # appears once a boot is healthy
```

Fix it by seeding the prefix from a populated Darling prefix (the launcher's own Setup self-test
creates one at `~/.cache/x86sim/a64testprefix`, ~25 MB), keeping the device's own data:

```sh
P=$HOME/.cache/x86sim/a64prefix-work
cp -a "$HOME/.cache/x86sim/a64testprefix" /tmp/dp-skeleton   # only needed once, as a source
rsync -a --ignore-existing /tmp/dp-skeleton/ "$P/"
chmod 700 "$P"                                                # darlingserver requires owner-only
rm -f "$P/.darlingserver.sock" "$P/.init.pid"                 # drop stale server markers
```

Only do this when the prefix is missing the skeleton: seeding an already-good prefix is pointless,
and overwriting an existing one can lose device state.

## 2. Boot the device with lazy AOT

The pre-translated AOT image on this box is **2835.8 MB of blocks against a 2 GiB shared arm64 code
cache**. Loaded eagerly it fills the cache, and SpringBoard then aborts in a loop:

```
assertion failed: !conf.shared_translations
Message:dynarmic: shared code cache full (2097152000 bytes)
arm64host: SIGABRT (code -6)
```

So the boot must set `X86SIM_A64_AOT_LAZY=1` (blocks load on demand). Save this as
`/tmp/boot-lazy.sh` (or anywhere) and run it:

```sh
#!/bin/bash
X=$HOME/.local/share/x86sim
cd "$X" || exit 1
export A64_DEVICE=$X/var/device-a64-work      # the device folder
export A64_ENV="X86SIM_A64_AOT_LAZY=1"        # env for launchd_sim inside the container
export SECS=1200                              # how long the boot may live
exec cli/libexec/arm64/boot-a64.sh
```

```sh
chmod +x /tmp/boot-lazy.sh
setsid nohup /tmp/boot-lazy.sh >/tmp/boot-lazy.log 2>&1 </dev/null &
```

Boot it this way rather than through the launcher GUI: the GUI's Start button boots **without**
`AOT_LAZY` here, which reproduces the SpringBoard crash loop.

`X86SIM_A64_CODECACHE_MB` looks like the obvious fix for that assert but does **not** help — the
shared cache kept its 2 GiB limit. `X86SIM_A64_AOT=0` does not help either; the `_LAZY=1` variant
does.

## 3. Check it came up

```sh
A=~/.local/bin/x86sim-0.7.3-x86_64.AppImage
$A aot --device work sim status                 # want: running  ... procs  (not "starting", not "off")
$A x86sim --phone work wait home 240            # prints a frame digest; dark≈0.02 + sat≈35 = home screen
$A x86sim --phone work screenshot /tmp/home.png # a 3.6 MB PNG means a real screen; ~15 KB = Apple logo
```

If `status` says `off` right after a boot you launched yourself, that is normal — `boot-a64.sh`
started directly does not write the CLI's pidfile. But do not settle for a screenshot as proof.

### Prove the boot is live, do not trust the frame

`screenshot` and `wait home` read `~/.local/share/x86sim/var/device-a64-<name>/data/framebuffer.bgra`,
which is a **file**: after a boot dies, they keep replaying its last frame and look convincing. On
2026-11-28 a session reported "booted" from `wait home` returning `{"seq": 619, ...}` twice, when the
device was off — both calls re-read a frame written at 23:09, and the "screenshot" they showed was the
previous session's screen. Three signals that cannot lie:

```sh
A=~/.local/bin/x86sim-0.7.3-x86_64.AppImage
$A aot --device work sim status                       # want running, with a proc count and CPU
ps -eo pid,stat,lstart,comm | grep -E 'boot-a64|launchd_sim|SpringBoard|darlingserver'
ls -la --time-style=+%H:%M:%S ~/.local/share/x86sim/var/device-a64-work/data/framebuffer.bgra
```

The framebuffer timestamp must be **newer than the boot you just started** (`starting` at 00:58 →
frame at 00:58:27, `running` 25 procs at 00:58:29). A frame older than the boot means you are looking
at a dead session's leftovers. `Zs` (`<defunct>`) `boot-a64.sh` entries are reaped by killing the
launcher that owns them: `x86sim-launcher` — a boot started through the GUI stays a zombie when it
dies, and a stale `~/.cache/x86sim/a64prefix-<name>/var/run/shellspawn.sock` then makes the next
`boot-a64.sh` print `== slim park status / parked:` and exit without booting anything.

Prefer the CLI boot once the device has ever been started that way — it writes the pidfile, so
`status` reports `starting` → `running` instead of `off`:

```sh
$A aot --device work sim start && $A aot --device work sim status
```

## 4. Install and launch the app

```sh
A=~/.local/bin/x86sim-0.7.3-x86_64.AppImage
$A x86sim --phone work install ios/xtool/SlicePilot.app
$A x86sim --phone work launch world.yemyat.slicepilot
$A x86sim --phone work app-state world.yemyat.slicepilot   # want: running, pid ..., foreground
$A x86sim --phone work screenshot /tmp/app.png
```

`ios/xtool/SlicePilot.app` is a *device* build; `install` converts it for the simulator (the tool
reports "a device build: install converts it for the simulator"), then AOT-precompiles it (`placeapp:
app tier 1 files`, `image ... .aot (1705 MB code, ...)`).

Two things an install can mean by failing, and how to tell them apart:

| message | what actually happened | fix |
|---|---|---|
| `appinstall.sh: line 23: .../data/var/log/x86sim-openurl.log: No such file or directory` then `install: no answer in 120 s` | the container never answered. `install` stages the request into `data/tmp/x86sim-openurl` and waits for the container's `com.x86sim.openurl` job (see it spawn in `run-a64-<name>/launchd.log`) to write that log; if the device is dead the request file just sits there forever | the device is not live — check step 3, do not retry blindly |
| `launch: no reply in 30 s`, `app-state`: `installed, not running` | FrontBoard timing out, usually while the AOT image is being rebuilt | stop and boot again (step 2), then launch |

Confirm an install really landed instead of trusting the exit code: the staged request disappears from
`data/tmp/x86sim-openurl`, a fresh `data/Containers/Bundle/Application/<UUID>/` appears, and
`app-state world.yemyat.slicepilot` reports a pid (`running, pid 2690 foreground, 201 MB`).

### Driving the UI from the CLI

`$A x86sim --phone work snapshot` prints the screen as elements with handles (`@e21 button "Browse"
id=square.grid.2x2.fill (275,794)`) and `tap @e21` presses one. Use the handle, not coordinates: a
pixel `tap 840 2530` produced a frame but never changed the selected tab, while `tap @e21` did.
Handles are renumbered by every snapshot, so take the snapshot and the tap in one shell invocation.
The same core is exposed as the MCP server's `snapshot` / `tap` tools.

## 5. Watch / drive it in a browser

The CLI run is headless — iOS renders into a shared-memory frame ring that only `screenshot` reads.
To see and control it:

```sh
A=~/.local/bin/x86sim-0.7.3-x86_64.AppImage
setsid nohup $A x86sim serve --bg --listen 0.0.0.0:7380 >/tmp/serve.log 2>&1 </dev/null &
$A x86sim serve status        # prints control + view-only URLs (tokens) and a QR code
```

- `--listen 0.0.0.0:7380` makes it reachable both as `http://127.0.0.1:7380/...` from Windows (WSL2
  localhost forwarding) and as `http://<wsl-ip>:7380/...` (this box's `.wslconfig` uses
  `networkingMode=NAT`).
- The URLs carry `?t=<token>`; the control token can tap, type and press buttons, the view-only one
  cannot. Treat them as credentials.
- `$A x86sim serve link --phone work --control --ttl 1h` mints a fresh expiring link.
- `$A x86sim serve --tailscale` / `--funnel` publish it off the box; neither `tailscale` nor
  `cloudflared` is installed here.
- Stop it with `$A x86sim serve stop` (this closes port 7380).

## 6. Stop the device

```sh
A=~/.local/bin/x86sim-0.7.3-x86_64.AppImage
$A aot --device work sim stop
```

A boot started directly with `boot-a64.sh` is not tracked by that command; kill it by process name
(`pkill -x boot-a64.sh`, `pkill -x boot-inner.sh`, plus `darlingserver`, `mldr`, `launchd_sim`,
`SpringBoard`). Never `pkill -f` a pattern that also appears in your own command line — it kills the
shell running it.

## Troubleshooting

| symptom | cause | fix |
|---|---|---|
| `Error connecting to shellspawn ...` / `Timed out waiting for shellspawn` | device prefix has no Darling skeleton | step 1 |
| `dynarmic: shared code cache full (2097152000 bytes)` + `SIGABRT` for SpringBoard, screen stuck on the Apple logo, SpringBoard pid keeps changing | 2.8 GB AOT image loaded eagerly into a 2 GiB cache | boot with `X86SIM_A64_AOT_LAZY=1` (step 2) |
| `screenshot`: `FileNotFoundError: ... 'ring'` | no framebuffer yet: device off, or still on the Apple logo | wait for `wait home`, re-check `sim status` |
| `wait home` / `screenshot` succeed but show an old screen | `framebuffer.bgra` is a file: a dead device replays its last frame | step 3's liveness test (status + `ps` + frame newer than the boot) |
| `boot-a64.sh` prints `== slim park status / parked:` and exits | stale `shellspawn.sock` / zombie `boot-a64.sh` still owned by `x86sim-launcher` | kill the launcher, move the stale socket aside, or `$A aot --device work sim start` |
| `launch: no reply in 30 s`, app `installed, not running` | FrontBoard timing out, typically while the AOT image is being rebuilt | stop + boot again (step 2), then launch |
| `darling` refuses the prefix (`must be a directory that you own`) | prefix permissions too open | `chmod 700 ~/.cache/x86sim/a64prefix-work` |

Useful logs while debugging a boot (all read-only):

```sh
A=~/.local/bin/x86sim-0.7.3-x86_64.AppImage
$A x86sim --phone work logs                                    # list job logs
$A x86sim --phone work logs com.apple.SpringBoard | head -20    # the arm64host abort, if any
tail -30 ~/.local/share/x86sim/var/run-a64-work/lsim.out        # launchd_sim / arm64host / simhost
tail -30 ~/.local/share/x86sim/var/run-a64-work/launchd.log     # job spawns
```

## Known gaps (environment, not the port)

- The AOT image (2835.8 MB) exceeding the 2 GiB shared code cache is an x86Sim side problem worth
  reporting upstream; `AOT_LAZY=1` is the workaround.
- The launcher GUI's Start button does not pass `AOT_LAZY` on this box, so it crash-loops SpringBoard
  — hence the direct `boot-a64.sh` in step 2.
- The launcher window on WSLg (`DISPLAY=:0`) has not been usable here: only Weston's root window is
  exposed and X capture fails, so the browser view (step 5) is the way to *see* the simulator.
- Google Sign-In UI (Elegoo Cloud + Nexprint FAC and MakerWorld / Bambu Lab loopback OAuth via
  `ASWebAuthenticationSession` + `world.yemyat.slicepilot` URL scheme) verified 2026-12-01 in
  x86Sim iOS 27.2: `simulator-slicepilot-google-elegoo-2026-12-01.png` (`ConnectSheet` Cloud tab
  with 4-colour Google button, `or` divider, and Terms consent dialog).
- Phase 5.3 live MQTT / CC2 LAN / CC1 SDCP / MJPEG camera viewer verified 2026-12-01 in x86Sim
  iOS 27.2: `simulator-slicepilot-cosmos-camera-2026-12-01.png` (COSMOS/Moonraker `/server/webcams/list`
  discovery + live MJPEG stream + snapshot shutter),
  `simulator-slicepilot-camera-fullscreen-2026-12-01.png` (fullscreen pinch-zoom MJPEG viewer with
  live temp/progress HUD pill), `simulator-slicepilot-cc2-mqtt-camera-2026-12-01.png` (Elegoo CC2
  LAN MQTT 3.1.1 registration, `method: 1002` status, `method: 2005` 4-spool Canvas with accurate
  swatch colours, `method: 1029` light control, `method: 1042` camera arm + `:8080/?action=stream`
  MJPEG), and `simulator-slicepilot-cc1-sdcp-camera-2026-12-01.png` (Elegoo CC1 SDCP WebSocket
  `Cmd 512`/`Cmd 1` firmware gate → `Cmd 324` Canvas + `Cmd 0` status + `:3031/video` MJPEG).
- Phase 6 hardware Metal 3D viewports verified 2026-12-01 in x86Sim iOS 27.2:
  `simulator-slicepilot-3d-cube-setup-2026-12-01.png` (`test_cube.stl` 3D build plate),
  `simulator-slicepilot-3d-gcode-cube-2026-12-01.png` (`test_cube_slicepilot.gcode` 199-layer
  concentric toolpaths), `simulator-slicepilot-3d-benchy-setup-2026-12-01.png` (downloaded 10.8 MB
  `3dbenchy.stl` rendered in Metal 3D), `simulator-slicepilot-3d-benchy-fullscreen-2026-12-01.png`
  (fullscreen 3D pose viewport), `simulator-slicepilot-3d-benchy-gcode-2026-12-01.png` (full
  479-layer `3dbenchy_slicepilot.gcode`, `7.5 MB`, `2h 3m 13s`, `11.3 g`, `3.8 m`), and
  `simulator-slicepilot-3d-gcode-cutaway-2026-12-01.png` (live Layer 240/479 cutaway).
- Phase 5.2 `BuildSecrets` + `ElegooCloudClient` + `LanPrinterClient` (COSMOS/Moonraker) verified
  2026-12-01 in x86Sim iOS 27.2: `simulator-slicepilot-live-thingiverse-2026-12-01.png` (Thingiverse
  live feed + photos with injected iOS token from `secrets/build.properties`, no token prompt),
  `simulator-slicepilot-connect-lan-2026-12-01.png` (`ConnectSheet` Local Network Moonraker entry),
  and `simulator-slicepilot-lan-moonraker-2026-12-01.png` (`PrinterView` connected to live Moonraker
  HTTP server polling Nozzle `215.4 °C → 220.0 °C`, Bed `60.2 °C → 60.0 °C`, Chamber `33.5 °C`).
- Phase 5.1 live `ModelBrowser` HTTP clients + `RemoteImage` thumbnail/gallery rendering verified
  2026-12-01 in x86Sim iOS 27.2: `simulator-slicepilot-live-home-2026-12-01.png` (live MakerWorld
  feed + photos), `simulator-slicepilot-live-printables-2026-12-01.png` (live Printables feed +
  photos), `simulator-slicepilot-live-detail-2026-12-01.png` (`3D BENCHY` photos, stats, threaded
  comments), and `simulator-slicepilot-benchy-setup-2026-12-01.png` (real 10.8 MB `3dbenchy.stl`
  downloaded over HTTPS and parsed by `libslic3r` to `59×31×48 mm`).
- The app now links the **real `libslice_core_ios.a` slicer engine** and bundles `profiles/` +
  `demo/` in `SlicePilot_SliceKit.bundle` (verified 2026-12-01:
  `simulator-slicepilot-home-real-engine-2026-12-01.png` clears the "Slicing engine missing" card,
  `simulator-slicepilot-print-setup-real-engine-2026-12-01.png` loads live Elegoo presets, and the
  full end-to-end flow — `simulator-slicepilot-connect-2026-12-01.png` →
  `simulator-slicepilot-demo-setup-2026-12-01.png` →
  `simulator-slicepilot-gcode-preview-2026-12-01.png` →
  `simulator-slicepilot-print-monitor-2026-12-01.png` — parses `demo/test_cube.stl` (`20×20×20 mm`)
  and slices real G-code (`test_cube_slicepilot.gcode`, `208 KB`, `10m 37s`, `4.0 g`, `1.3 m`,
  `100` layers) into `SliceFlowView` and `PrintMonitorView`).
