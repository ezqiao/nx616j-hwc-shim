#!/system/bin/sh
#
# Magisk late_start service.
#
# The kernel always boots on the primary panel, but the density override from a
# previous rear-panel session lives in Settings and survives a reboot. Left
# alone, the front screen comes up at 320 dpi instead of 440 and everything looks
# undersized. Normalise once the framework is up.
#
# Only touches density when the primary panel is actually active, so it never
# fights a rear-panel session that someone restored on purpose.

MODDIR=${0%/*}
LCD=/sys/kernel/lcd_enhance/lcd_state

(
  # wait for the framework; wm/dumpsys are useless before boot completes
  i=0
  while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 120 ]; do
    sleep 5
    i=$((i + 1))
  done
  sleep 8

  [ -r "$LCD" ] || exit 0
  case "$(cat "$LCD")" in
    0|2) ;;          # primary panel active
    *) exit 0 ;;     # rear panel active: leave it alone
  esac

  wm density reset >/dev/null 2>&1
) &
