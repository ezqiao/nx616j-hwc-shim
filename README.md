# nx616j dual-screen HWC fix

Fixes the Nubia X (`nx616j`) rear display on LineageOS 22.2: after switching to
the 720×1520 rear panel the image lands in the **top-left two thirds** of the
panel and touch is misaligned. This makes the rear display fill the panel
correctly.

Everything here is userspace only — no kernel change, no full-ROM rebuild.

- **Target:** LineageOS 22.2 (Android 15), `nx616j`, stock kernel 4.9
- **Result:** `hwcomposer.qcom.so` wrapper, shipped as a Magisk module
- **Build:** GitHub Actions, ~1 minute, no Android source tree required

---

## The bug

`service call SurfaceFlinger 1035 i32 1` switches HWC to the rear panel's display
config. `HWCDisplay::SetActiveDisplayConfig()` only records the new config; the
DSI timing is reprogrammed later in `HWCDisplayPrimary::Validate()`. Neither
path touches the **layer mixer** or the **framebuffer**.

Both are sized exactly once, in `HWDeviceDRM::Init()`:

```
HWDeviceDRM::PopulateDisplayAttributes: Display attributes[1]: WxH: 720x1520 ...
HWDeviceDRM::UpdateMixerAttributes:      Mixer WxH 1080x2280 for Peripheral Display
DisplayBase::SetFrameBufferConfig:       New framebuffer resolution (1080x2280)
HWCDisplay::SetFrameBufferResolution:    New framebuffer resolution (1080x2280)
```

Note the second line: even when HWC starts up with the **rear** panel already
active, the mixer is pinned to 1080×2280 — it takes the maximum of every timing
the panel exposes, which is the main LCD. So the composition stays 1080×2280 and
is cropped by a 720×1520 panel: `720 / 1080 = 0.667` — exactly the "two thirds"
symptom.

Restarting the composer HAL does not help: the pin happens on every init. This
was verified on device, which also rules out "boot directly into the rear panel".

QtI's closed vendor blob (`hwcomposer.sdm845.so` shipped with MoKee) calls
`SetFrameBufferResolution()` + `SetMixerResolution()` on the switch. The open
source display HAL does not. That is the entire difference.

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
2. forwards `HMI.methods->open()` to it and takes the returned `hwc2_device_t`
3. replaces `getFunction` with our own, which swaps in a trampoline for
   `HWC2_FUNCTION_SET_ACTIVE_CONFIG` (descriptor 22)
4. in the trampoline: call stock `set_active_config()`, then call the two
   exported C++ methods the stock code forgot

```
HWCDisplay::SetFrameBufferResolution(w, h)      _ZN3sdm10HWCDisplay24SetFrameBufferResolutionEjj
HWCDisplayBuiltIn::SetMixerResolution(w, h)     _ZN3sdm17HWCDisplayBuiltIn18SetMixerResolutionEjj
```

Both are `GLOBAL DEFAULT` in the stock library, so `dlsym()` is enough — no
headers, no class layout needed.

The one genuinely awkward part is that HWC2 passes a display **index**, not a
pointer, so the trampoline has to find the `HWCDisplay*` itself. It scans the
`HWCSession` object for a pointer whose first word is
`_ZTVN3sdm17HWCDisplayBuiltInE + 16`. On this device only slot 0 is ever
populated, so the match is unique. Reads go through `/proc/self/mem` so that
walking off the end of the object returns `EFAULT` instead of crashing the HAL.

## Install

1. Download `nx616j-hwc-dualscreen-v1.0.0.zip` from the latest release (or the
   run artifact).
2. Magisk → Modules → *Install from storage* → pick the zip → reboot.
3. Switch to the rear panel:

```sh
# as root (adb root works on this userdebug build)
echo 3 > /sys/kernel/lcd_enhance/lcd_state      # 3 = rear, 2 = main
# power cycle the panel so dsi_bridge_enable applies it
input keyevent 223; sleep 3; input keyevent 224
cmd display set-user-preferred-display-mode 720 1520 68 0
```

The rear panel should now fill completely.

Check that the wrapper loaded and did its job:

```sh
adb logcat -s hwcshim
# expected:
#   loaded, stock module=ok fb=ok mixer=ok vtable=ok
#   intercepting HWC2_FUNCTION_SET_ACTIVE_CONFIG
#   set_active_config(display=0 config=1) -> 0
#   HWCDisplay found at session+0x...
#   SetFrameBufferResolution(720x1520) -> 0
#   SetMixerResolution(720x1520) -> 0
```

Override the config → resolution map if yours differs:

```sh
setprop persist.hwcshim.cfg0 1080x2280
setprop persist.hwcshim.cfg1 720x1520
```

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

## Evidence / related reading

- XDA thread: <https://xdaforums.com/t/rom-official-lineageos-22-2-weeklies-for-nubia-x.4767749/>
  - maintainer confirming the rear display is supported: `post-90542211`
  - root cause + source patch by wxin924: `post-90636333`
  - "not merged upstream": `post-90652707`
- LineageOS quirk page: <https://wiki.lineageos.org/quirks/changing_screen_resolution/>

The `UpdateMixerAttributes: Mixer WxH 1080x2280` line quoted above, and the fact
that restarting the composer HAL does not change it, were measured on a real
nx616j and are not part of wxin924's report.

## License

MIT for the wrapper and build files. The patch is a derivative of
`LineageOS/android_hardware_qcom_sdm845_display` (Apache-2.0 / BSD).
