# Track B — patch the display HAL and build it properly

This is the fix that actually belongs upstream. It needs a full LineageOS tree
(~150 GB disk, 16 GB RAM), so it does not fit on a free CI runner — that is the
only reason Track A exists.

## The change

`patch/0001-rebuild-mixer-and-framebuffer-on-config-switch.patch` applies to
`LineageOS/android_hardware_qcom_sdm845_display`, branch `lineage-22.2`.

It is inserted in `HWCDisplayPrimary::Validate()`, immediately after the config
is actually pushed to the display interface:

```cpp
if (config_pending_) {
  if (display_intf_->SetActiveConfig(display_config_) != kErrorNone) {
    DLOGW("Invalid display config %d", display_config_);
    display_intf_->GetActiveConfig(&display_config_);
  }

  DisplayConfigVariableInfo var_info = {};
  if (display_intf_->GetConfig(display_config_, &var_info) == kErrorNone &&
      var_info.x_pixels && var_info.y_pixels) {
    SetFrameBufferResolution(var_info.x_pixels, var_info.y_pixels);
    SetMixerResolution(var_info.x_pixels, var_info.y_pixels);
  }
}
```

Placing it here rather than inside `SetActiveDisplayConfig()` matters: the latter
only records intent (`config_pending_ = true`), the timing is reprogrammed later
during `Validate()`. Resizing the mixer before the timing is applied would leave
one frame composited at the wrong size.

## Build

```sh
repo init -u https://github.com/LineageOS/android.git -b lineage-22.2
repo sync -c -j"$(nproc)" --no-clone-bundle --no-tags
source build/envsetup.sh
breakfast nx616j
m hwcomposer.qcom
```

Result: `out/target/product/nx616j/vendor/lib64/hw/hwcomposer.qcom.so`, which
drops into the same Magisk module layout this repo already uses
(`system/vendor/lib64/hw/hwcomposer.qcom.so`) — but without the `.real.so` stash,
since it replaces the library outright.

## Upstream considerations

`android_hardware_qcom_sdm845_display` is shared by every sdm845 device
(OnePlus 6/6T, Mi 8, POCO F1, Mi MIX 2S, …). Calling
`SetFrameBufferResolution()` unconditionally on every config change is a
behaviour change for all of them, so a review on
<https://review.lineageos.org/q/project:LineageOS%2Fandroid_hardware_qcom-caf_sdm845_display>
will ask for it to be scoped — e.g. only rebuild when the new config's
resolution actually differs from the current framebuffer size:

```cpp
DisplayConfigVariableInfo current = {};
display_intf_->GetFrameBufferConfig(&current);
if (current.x_pixels != var_info.x_pixels || current.y_pixels != var_info.y_pixels) {
  SetFrameBufferResolution(var_info.x_pixels, var_info.y_pixels);
  SetMixerResolution(var_info.x_pixels, var_info.y_pixels);
}
```

Note the repo path differs between Gerrit (`.../android_hardware_qcom-caf_sdm845_display`,
403 on anonymous clone) and the GitHub mirror actually used by `repo sync`
(`LineageOS/android_hardware_qcom_sdm845_display`).
