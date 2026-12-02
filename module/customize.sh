#!/system/bin/sh
# Magisk installer hook.
#
# The shim cannot ship the stock HAL (it is proprietary), so stash a copy of it
# next to the shim at install time. At install time the module is not mounted
# yet, so /vendor/lib64/hw/hwcomposer.qcom.so is still the untouched stock
# library.

ui_print "- nx616j dual-screen HWC shim"

STOCK="/vendor/lib64/hw/hwcomposer.qcom.so"
STASH="$MODPATH/system/vendor/lib64/hw/hwcomposer.qcom.real.so"

# On an upgrade the module is already mounted, so $STOCK is our own shim and the
# only copy of the stock library is the one stashed by the previous version.
# Look for that before falling back to the vendor partition.
MODID_GUESS=nx616j_hwc_dualscreen
for OLD in "/data/adb/modules/$MODID_GUESS" "/data/adb/modules_update/$MODID_GUESS"; do
  [ -f "$OLD/system/vendor/lib64/hw/hwcomposer.qcom.real.so" ] || continue
  cp -f "$OLD/system/vendor/lib64/hw/hwcomposer.qcom.real.so" "$STASH"
  ui_print "- reused stashed stock HAL from $OLD"
  break
done

if [ ! -f "$STASH" ] && [ -f "$STOCK" ]; then
  STOCK_SIZE=$(stat -c %s "$STOCK" 2>/dev/null || echo 0)
  # The stock library is ~292 KB; the shim is ~9 KB. Anything smaller means we
  # are looking at our own shim (reinstall over an active module) or at nothing.
  if [ "$STOCK_SIZE" -gt 100000 ]; then
    cp -f "$STOCK" "$STASH"
    ui_print "- stashed stock HAL (${STOCK_SIZE} bytes)"
  else
    ui_print "! stock HAL looks replaced (${STOCK_SIZE} bytes), no stash available"
  fi
fi

if [ ! -f "$STASH" ]; then
  abort "! no stock hwcomposer.qcom.so copy available - disable this module, reboot, then reinstall"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$STASH" 0 0 0644
set_perm "$MODPATH/system/vendor/lib64/hw/hwcomposer.qcom.so" 0 0 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755

# The stock copy is a new file under /vendor/lib64/hw, so Magisk labels it
# system_file; hal_graphics_composer_default may only read vendor_file and the
# HWC HAL crash-loops on boot without this. Magisk may re-label the tree again
# at mount time, which is why post-fs-data.sh retries, and sepolicy.rule is the
# final fallback.
if chcon u:object_r:vendor_file:s0 "$STASH" 2>/dev/null; then
  ui_print "- relabelled stock HAL to vendor_file"
else
  ui_print "! chcon refused; sepolicy.rule will grant access instead"
fi

ui_print "- installed; reboot to apply"

# Drop the helpers where they are easy to reach: the module itself is mounted
# read-only, so users would otherwise have to guess the module path.
for f in nx_display.sh probe_state.sh; do
  [ -f "$MODPATH/tools/$f" ] || continue
  if cp -f "$MODPATH/tools/$f" "/data/local/tmp/$f" 2>/dev/null; then
    chmod 0755 "/data/local/tmp/$f"
  fi
done
ui_print "- switch panels: su -c 'sh /data/local/tmp/nx_display.sh rear|main'"
ui_print "- diagnose:      su -c 'sh /data/local/tmp/probe_state.sh'"
