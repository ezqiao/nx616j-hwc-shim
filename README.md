# nx616j dual-screen HWC fix

Fixes the Nubia X (`nx616j`) rear display on LineageOS 22.2. After switching to
the 720×1520 rear panel the image does not match the panel — it renders as if the
screen were still 1080×2280, so only about two thirds of the composition is
visible. This makes the rear panel fill correctly.

Everything here is userspace only — no kernel change, no full-ROM rebuild.

- **Target:** LineageOS 22.2 (Android 15), `nx616j`, stock kernel 4.9
- **Result:** `hwcomposer.qcom.so` wrapper, shipped as a Magisk module
- **App:** one button to swap panels — see [the app](#the-app)
- **Build:** GitHub Actions, ~1 minute, no Android source tree required
- **Status:** verified on a real nx616j — rear panel fills, both directions

---

## The bug

One number is wrong: the **framebuffer** keeps the size HWC initialised with.

`service call SurfaceFlinger 1035 i32 1` switches the display config to the rear
panel's timing. The stock blob handles the layer mixer correctly — its own log
shows it resizing on every switch:

```
HWDeviceDRM::UpdateMixerAttributes: Mixer WxH 1080x2280 for Peripheral Display
... switch to config 1 ...
HWDeviceDRM::UpdateMixerAttributes: Mixer WxH 720x1520 for Peripheral Display
```

The framebuffer is never touched, so it stays at the value from
`HWDeviceDRM::Init()`:

```
DisplayBase::SetFrameBufferConfig: New framebuffer resolution (1080x2280)
HWCDisplay::SetFrameBufferResolution: New framebuffer resolution (1080x2280)
```

Composition therefore happens at 1080×2280 while the pipe downstream is
720×1520. `720 / 1080 = 0.667` — the "two thirds" symptom.

Restarting the composer HAL does not help: even when HWC starts up with the rear
panel already active, the framebuffer is pinned to the maximum of every timing
the panel exposes. That was measured on device and rules out "boot into the rear
panel" as a workaround.

The closed QTI blob MoKee ships calls `SetFrameBufferResolution()` on the switch.
The open source display HAL does not. That is the entire difference.

## Two ways to fix it

| | Track A — wrapper (this repo's CI) | Track B — patch the HAL |
|---|---|---|
| Build | ~1 min on a free GitHub runner | needs a full LineageOS tree (150 GB+), hours |
| Ships | one `.so` + Magisk module | rebuilt `hwcomposer.qcom.so` |
| Risk | low, fully reversible | low, but heavy |
| Upstreamable | no | yes — see `patch/` and `docs/track-b.md` |

Track A exists because Track B does not fit in a free CI runner. Track B is the
"proper" fix and is what should eventually go to LineageOS Gerrit.

## Track A: how the wrapper works

`/vendor/lib64/hw/hwcomposer.qcom.so` is replaced by a small library that:

1. `dlopen()`s the stock library, which the installer stashed as
   `hwcomposer.qcom.real.so`
2. forwards `HMI.methods->open()` to it
3. starts a watcher thread that polls `HWCSession::GetActiveConfigIndex()`
   (falling back to `HWCDisplay::GetActiveConfig()` once the display object is
   known) every 200 ms
4. when the config changes, waits a few frames for the DSI timing to settle and
   calls the method the stock code forgets:

```
HWCDisplay::SetFrameBufferResolution(w, h)   _ZN3sdm10HWCDisplay24SetFrameBufferResolutionEjj
```

The symbol is `GLOBAL DEFAULT` in the stock library, so `dlsym()` is enough — no
headers, no class layout needed. The mixer is left alone: the stock blob already
gets that right.

HWC2 passes a display **index**, not a pointer, so the wrapper has to find the
`HWCDisplay*` itself. It scans the `HWCSession` object for a pointer whose first
word is the `HWCDisplayBuiltIn` vtable (`_ZTVN3sdm17HWCDisplayBuiltInE + 16`, and
`+24` for a secondary base). On this device only slot 0 is ever populated, so the
match is unique. Reads go through `/proc/self/mem`, so walking past the end of
the object returns `EFAULT` instead of crashing the HAL. The offset it settled on
is `session+0xB8`.

### Why not hook `getFunction`?

The obvious approach — intercept `HWC2_FUNCTION_SET_ACTIVE_CONFIG` — does not
work on this blob. SurfaceFlinger builds its HWC dispatch table once, from a
device it obtained before the wrapper could see it, and then never asks again:
the counter recorded exactly **two** `getFunction` calls, both with a non-descriptor
argument, and **zero** interceptions of descriptors 22 (`SET_ACTIVE_CONFIG`) or
64 (`SET_ACTIVE_CONFIG_WITH_CONSTRAINTS`). Polling the session is the path that
actually runs.

## Install

1. Download `nx616j-hwc-dualscreen-*.zip` from the latest release (or a run
   artifact).
2. Magisk → Modules → *Install from storage* → pick the zip → reboot.
3. Switch panels with the bundled helper:

```sh
su -c 'sh /data/local/tmp/nx_display.sh rear'    # to the rear panel
su -c 'sh /data/local/tmp/nx_display.sh main'    # back to the front
su -c 'sh /data/local/tmp/nx_display.sh state'   # what is active now
```

The installer copies the helper to `/data/local/tmp/nx_display.sh`; the source is
`tools/nx_display.sh`.

It does four things, in this order:

| step | primary panel | rear panel |
|---|---|---|
| density | `wm density reset` (440) | `wm density 320` |
| `lcd_state` | `2` | `3` |
| display config (`SurfaceFlinger` 1035) | `0` → 1080×2280@60 | `1` → 720×1520@68 |
| backlight | re-push the framework brightness (both panels) | ← |

Density goes first because changing it is a configuration change and the activity
relaunch is the slowest step (~1 s); running it before the panel moves hides it
behind the switch instead of leaving the new panel at the wrong dpi afterwards.

The display config must come *after* the panel: it is validated against the
panel in use, and the wrapper sizes the framebuffer from the resulting config.
A whole switch takes ~8 s. The screen never blanks and the current app stays in
front.

Note that `2`/`3` are the values you **write**; once the bridge has programmed a
panel it rewrites the file to `0` (primary) or `1` (rear). Reading the sysfs node
therefore tells you what is *applied*, not what you asked for — `state` maps both
encodings. A freshly booted device reads `0`.

`cmd display set-user-preferred-display-mode` looks like the right call but only
records a preference on this build — it never reaches SurfaceFlinger, which is
why the helper uses the transaction directly.

### The sequence: blank, density, request, mode, light

The helper blanks on purpose. Four things have to agree, and three of them are
visible if you do them in the open:

| step | what happens | why it is here |
|---|---|---|
| 1 backlight <- 0 | screen goes dark | must come *first*: a pending request freezes the backlight |
| 2 `wm density` | every activity relaunches and relayouts | invisible while dark |
| 3 `lcd_state` <- 3/2 | the swap is *requested*, nothing more | the store handler only records the number |
| 4 `SurfaceFlinger 1035` | display comes up in the other mode | this is the call that reprograms the bridge |
| 5 backlight <- level | screen comes back at the framework's level | verified, because lost writes are silent |

Whole thing is about a second: the dark window measured on the device is
0.6-1.0 s, and the screen is lit again before the animation of a normal
brightness change would have finished.

Step 2 is the reason for the blank. A density change is a configuration change:
every activity relaunches at the new dpi. Done with the panel lit, that is a
visible flicker of half-resized widgets - and switching *back* to the primary
panel used to finish with the old 320 dpi still in effect for a second, which is
the "dpi delay" this ordering removes.

### Who actually swaps the panel

Not the backlight, and this is where an earlier version of this helper was
wrong. `lcd_state_store()` only assigns the number:

```c
lcd_states = val;                       /* drivers/gpu/drm/msm/nubia_disp_preference.c */
```

The bridge is reprogrammed in `dsi_panel_switch()`, which the kernel reaches from
`dsi_display_enable()` when the display is brought up in a mode flagged
`DSI_MODE_FLAG_DMS` - which is exactly what a SurfaceFlinger switch to the
720x1520 mode does. So the request has to be in place *before* transaction 1035,
and 1035 is what does the work:

```
# echo 3 > /sys/kernel/lcd_enhance/lcd_state
[ZtemtDisp] [lcd_state_store: 220] lcd_state value = 3
# service call SurfaceFlinger 1035 i32 1
msm-dsi-panel:[dsi_panel_switch:4741] Panel switching switch_panel_resource =1 lcd_states =3
dsi-drm:[dsi_bridge_enable] jbc switch to second panel completed lcd_states =1
```

`lcd_state` reads 0 (primary) or 1 (rear) once the bridge is done; 2 and 3 are
requests it has not consumed yet. That distinction is the only trustworthy
progress signal, and it is why the helper polls the raw file instead of
believing the value it just wrote.

The same code also explains the frozen backlight. For as long as `lcd_states`
holds a request, `dsi_panel_set_backlight()` refuses to do anything:

```
dsi_panel_set_backlight: it is switching do not need to setbacklight!
```

Two consequences the sequence above is built around:

- the blank has to happen **before** the request - afterwards every backlight
  write is dropped until the mode switch completes;
- the restore has to happen **after** the panel settles, and it has to check what
  the file actually says, because a dropped write looks exactly like a successful
  one to the caller.

The comparison in `light_up()` is fuzzy on purpose. `max_brightness` reports
4095, but the driver clamps what it is handed - 4005 in one boot, 3895 in the
next - so a strict read-back check retries forever and then "falls back" to some
unrelated level, which is how an earlier build left a switched screen at 1024.
A clamp counts as success; a dropped write does not, and a dropped write leaves
the level at 0 right after the blank.

The framework's own idea of the brightness is the source of truth for the final
level: `DisplayPowerController` caches it and does not resend it after a display
reconfigure, so a value that never reached the panel stays lost until the user
touches the brightness slider. That was the original "rear panel stays black
until you lock and unlock" bug; restoring the framework's level instead of the
snapshot is what closes it for good.

### When it fails

Every step after the snapshot is guarded, and all of them funnel into one
rollback: the old panel, the old config, the old density and the old backlight,
put back through the same blank/swap/light path so the screen cannot be left
dark. The snapshot also goes to `/data/local/tmp/nx616j_panel.orig`, because a
`kill -9` gives no trap a chance to run — `recover` reads that file and restores
from it, and the app calls it on its own if it ever finds the backlight at 0.

A lock directory keeps two taps from interleaving: the second one would otherwise
snapshot a half-switched state and "restore" it.

```sh
su -c 'sh /data/local/tmp/nx_display.sh state'
# brightness= 0.5 framework, 2047 backlight      <- these two must agree
```

Density matters for usability rather than correctness: the rear panel is 320 dpi
but the system density is 440, so leaving it alone gives oversized UI and a
narrower layout. The override lives in Settings and survives a reboot, while the
kernel always boots on the primary panel — so `service.sh` resets it to 440 once
the framework is up, but only when the primary panel is the active one.

### Verifying it worked

The wrapper cannot write to logcat or stderr on this device — the same process
logs its `SDM` tag fine, but nothing from the wrapper ever appears. It therefore
publishes `hwcshim_state[80]`, an exported array that root can read straight out
of the process:

```sh
su -c 'sh /data/local/tmp/probe_state.sh'   # or read it by hand, see below
```

What you want to see after a switch: `SETFB_CALLS` incremented, `SETFB_RC = 0`,
and the HAL's own confirmation in logcat:

```
DisplayBase::SetFrameBufferConfig: New framebuffer resolution (720x1520)
HWCDisplay::SetFrameBufferResolution: New framebuffer resolution (720x1520)
```

Override the config → resolution map if yours differs:

```sh
setprop persist.hwcshim.cfg0 1080x2280
setprop persist.hwcshim.cfg1 720x1520
```

## The app

Typing a command to swap panels is a silly way to use a dual-screen phone, so
`app/` puts two icons on the home screen:

- **双面屏** — a status card (which panel, its size, dpi, backlight) and one
  button.
- **副屏切换** — a shortcut that does nothing but switch. Tap it and the panel
  changes; there is no second step, and no choosing a direction, because the
  helper reads the live panel and goes the other way.

<img src="docs/app.png" width="320" alt="the app, running on the rear panel">

The shortcut looks like an empty black screen, and that is the point: a switch
spends most of its life with the backlight at 0, so the only thing it could show
is the half second before the panel goes dark. It draws a dot and a line of text,
starts `nx_display.sh toggle`, and finishes the moment the switch is done - which
is why it lives in its own task and stays out of recents.

Both entries are ordinary `LAUNCHER` activities, so "副屏切换" can be dragged
out of the app drawer onto the workspace and then it is a one-tap switch from the
home screen:

<img src="docs/desktop-shortcut.png" width="420" alt="the switch shortcut on the home screen">

Measured from that icon, primary → rear: 1.55 s from tap to a lit 720×1520
frame, of which 0.9 s is the dark window. Rear → primary 1.27 s. The launcher is
the resumed activity again afterwards - the switch leaves no task behind.

Neither screen is a reimplementation. The app ships `tools/nx_display.sh` inside
the APK as an asset, writes it to `/data/local/tmp/nx616j_panel.sh` through `su`,
runs it and prints what it said. One implementation, so the module and the app can
never disagree about which sysfs value or display config means what.

- Root is required (Magisk); the first tap pops the usual prompt.
- A switch takes about a second: blank, set the density behind the dark screen,
  register the panel, move the display config (which performs the swap), light
  the new panel at the level the framework wants. A failure at any step rolls all
  four back, through the same path.
- The status card also repairs a screen left dark by an interrupted switch: if
  the backlight reads 0 it runs `recover`, at most twice.
- Built in CI with `aapt2` → `javac` → `d8` → `apksigner`, no Gradle and no
  AndroidX: see `app/build.sh`, about 30 s.
- `app/keystore/release.jks` is committed so that updates keep the same
  signature, with the password in the workflow. It signs nothing but this app,
  and it is not a secret worth protecting — re-key if you fork.

```sh
adb install -r nx616j-panel-1.5.apk
```

Both activities also take the panel as an extra or a mode, which is how this is
tested without tapping anything:

```sh
adb shell am start -n com.ezqiao.nx616j.panel/.MainActivity --es mode rear
adb shell am start -n com.ezqiao.nx616j.panel/.QuickSwitchActivity
```

## Verified on device

LineageOS 22.2 (Android 15), `nx616j`, Magisk 31.1, module installed, clean boot,
then two full `main → rear → main` cycles. Numbers read out of the running HAL
with `probe_state.sh`:

| | boot (primary) | after `rear` | after `main` | after a second round trip |
|---|---|---|---|---|
| `HWCSHIM_ST_CFG_SEEN` | 0 | 1 | 0 | 1 → 0 |
| `HWCSHIM_ST_SETFB_CALLS` | 0 | 1 | 2 | 3 → 4 |
| `HWCSHIM_ST_SETFB_RC` | — | 0 | 0 | 0 |
| `wm size` | 1080×2280 | 720×1520 | 1080×2280 | 720×1520 / 1080×2280 |
| `wm density` | 440 | 320 | 440 | 320 / 440 |
| `screencap` | 1080×2280 | 720×1520 | 1080×2280 | 720×1520 / 1080×2280 |

Every `SETFB_RC` was `0`, both directions, and the captured frames are bit-exact
the panel's own resolution — no letterboxing, no scaling. The watcher had run
3000+ polls at that point without a single failure (`ST_POLL_TICKS` ==
`ST_POLL_OK`).

| rear panel (720×1520) | primary panel (1080×2280) |
|---|---|
| ![rear panel](docs/rear-panel.png) | ![primary panel](docs/primary-panel.png) |

Both screenshots are raw `screencap` output, not photos of the device — which is
the point: the composition is 720×1520 when the rear panel is up, so the panel
has nothing to crop.

For v1.3.0 the same round trip was driven by one tap in the app rather than a
shell: 4 s from tap to a 720×1520 frame, `SETFB_CALLS` up by one, and the
activity was still `topResumedActivity` afterwards.

### v1.4: the measured dark window

`lcd_state` and the backlight sampled every 100 ms while the helper ran,
rear → primary:

| uptime | `lcd_state` | backlight | |
|---|---|---|---|
| 11970.16 | 1 | 0 | blank — the dark window starts |
| 11970.36 | 2 | 0 | request written |
| 11970.77 | 0 | 0 | bridge done, display is in the other mode |
| 11971.01 | 0 | 4005 | lit |

0.85 s dark, ~1.2 s from tap to a lit 1080×2280 frame. The intermediate `2` is
the tell that this is the order that works: the request is visible for exactly
as long as the bridge needs it.

Interrupts, all on the same device:

| what was done | result |
|---|---|
| `SIGTERM` during the blank | exit 130, panel never moved, backlight back to 4005, density back to 440 |
| `SIGTERM` right after the request | rollback re-runs the forward path to the old panel: primary, 1080×2280, 440 dpi, lit |
| `kill -9` after the mode switch, before the light | screen left dark on the *rear* panel; `recover` puts primary back and relights it — this is the case the app repairs on its own |
| two `toggle`s started together | the second waits for the lock, snapshots the finished state and reports "already on …" instead of switching back |
| screen dimmed (0.05) before a switch | comes back at the framework's level, not at the stale snapshot: the two can disagree, and the framework is the one that will never correct itself |

## Uninstall / recover

Disable the module in Magisk and reboot, or from a shell with root:

```sh
touch /data/adb/modules/nx616j_hwc_dualscreen/disable
reboot
```

If the display never comes up (worst case), the device still boots and `adb`
works — remove the module directory and reboot:

```sh
adb shell su -c 'rm -rf /data/adb/modules/nx616j_hwc_dualscreen && reboot'
```

## Gotcha: the stock HAL copy needs a vendor_file label

The wrapper `dlopen()`s a copy of the stock library. That copy is a **new** file
under `/vendor/lib64/hw`, so Magisk mounts it with the `system_file` label while
the HWC process runs as `hal_graphics_composer_default`, which may only read
`vendor_file`. The result is not a graceful failure: the HAL dies on every
start, init restarts it, and the device hangs on the boot logo. The audit line is

```
avc: denied { read } for name="hwcomposer.qcom.real.so" dev="sda10"
  scontext=u:r:hal_graphics_composer_default:s0
  tcontext=u:object_r:system_file:s0 tclass=file permissive=0
```

and `dlopen()` reports it as a misleading `library ... not found`.

Three layers deal with it: `customize.sh` runs `chcon u:object_r:vendor_file:s0`
at install time, `post-fs-data.sh` retries after Magisk has mounted the module,
and `sepolicy.rule` grants the access outright if the relabel is refused.

If you ever boot-loop after installing: the device is **not** bricked, adb works
even while it hangs on the logo.

```sh
adb shell su -c 'touch /data/adb/modules/nx616j_hwc_dualscreen/disable'
adb reboot
```

## Build locally

```sh
NDK=$ANDROID_NDK_HOME
CC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android33-clang
$CC -shared -fPIC -O2 -Ishim -o hwcomposer.qcom.so shim/hwc_wrap.c -ldl -llog
```

## Repository layout

```
shim/hwc_wrap.c        the wrapper (one .so, ~9 KB)
shim/hwc_abi.h         minimal hw_module_t / hw_device_t / hwc2_device_t layout
module/                Magisk module: customize.sh, post-fs-data.sh, service.sh,
                       sepolicy.rule
tools/nx_display.sh    panel switch helper (blank, density, panel, config, light)
app/                   panel switch app: two activities, no AndroidX, no Gradle
app/build.sh           aapt2 -> javac -> d8 -> apksigner
patch/                 upstream source patch for LineageOS Gerrit (track B)
docs/track-b.md        how to submit track B
```

## Evidence / related reading

- XDA thread: <https://xdaforums.com/t/rom-official-lineageos-22-2-weeklies-for-nubia-x.4767749/>
  - maintainer confirming the rear display is supported: `post-90542211`
  - root cause + source patch by wxin924: `post-90636333`
  - "not merged upstream": `post-90652707`
- LineageOS quirk page: <https://wiki.lineageos.org/quirks/changing_screen_resolution/>

The measurements quoted above (mixer does follow the config, framebuffer does
not, restarting the composer HAL does not help, `getFunction` is never asked for
`setActiveConfig`) come from a real nx616j and are not part of wxin924's report.

## License

MIT for the wrapper and build files. The patch is a derivative of
`LineageOS/android_hardware_qcom_sdm845_display` (Apache-2.0 / BSD).
