#!/system/bin/sh
# Runs after Magisk has mounted the module (so /vendor/... is the merged tree)
# and after sepolicy.rule has been loaded.
#
# The stock HAL copy is a *new* file under /vendor/lib64/hw, so Magisk gives it
# the system_file label. The HWC process runs as hal_graphics_composer_default
# and may only read vendor_file. Try to relabel in place; sepolicy.rule is the
# fallback if the relabel is refused by policy.
MODDIR="${0%/*}"
REAL="/vendor/lib64/hw/hwcomposer.qcom.real.so"

log() {
  echo "hwcshim: $*" > /dev/kmsg 2>/dev/null
}

if [ ! -f "$REAL" ]; then
  log "real library missing at $REAL - module will not work"
  exit 0
fi

BEFORE="$(ls -Z "$REAL" 2>/dev/null | awk '{print $1}')"
if chcon u:object_r:vendor_file:s0 "$REAL" 2>/dev/null; then
  AFTER="$(ls -Z "$REAL" 2>/dev/null | awk '{print $1}')"
  log "relabelled stock HAL: ${BEFORE:-?} -> ${AFTER:-?}"
else
  log "chcon refused (label stays ${BEFORE:-?}); relying on sepolicy.rule"
fi
