#!/system/bin/sh
#
# nx_display.sh - switch between the two physical panels of the Nubia X (NX616J)
#                 on LineageOS 22.2, keeping resolution and density in sync.
#
# LineageOS ships no front-end for the rear panel. Four things have to move:
#
#   1. panel routing   /sys/kernel/lcd_enhance/lcd_state
#                      2 = primary panel, 3 = rear panel   (0/1/4 are rejected)
#                      Afterwards the driver rewrites the file to 0 (primary) or
#                      1 (rear), so a read-back says "applied", not "requested".
#   2. display config  SurfaceFlinger transaction 1035 <config id>
#                      config 0 = 1080x2280@60 (primary), 1 = 720x1520@68 (rear)
#   3. density         440 for the primary panel, 320 for the rear (its own dpi)
#   4. backlight       re-applied *after* the switch, see below
#
# ## Why the backlight step exists
#
# `lcd_state` does not switch anything by itself: the store handler only records
# the request. The panel is really swapped inside dsi_panel_set_backlight(), and
# it happens on the call that drives the backlight to 0 - i.e. when the display
# blanks. That call runs dsi_panel_switch() and, ~250 ms later,
# dsi_bridge_enable() programs the new panel and clears the driver's
# "is_switching" flag.
#
# While that flag is set, dsi_panel_set_backlight() returns early:
#
#   dsi_panel_set_backlight: it is switching do not need to setbacklight!
#
# So if the framework's next brightness write lands inside that ~250 ms window it
# is swallowed, the backlight stays at 0 and the panel is lit but black. Nothing
# re-sends the value, because DisplayPowerController believes the brightness it
# asked for was applied. That is the "black until you lock and unlock" bug: the
# unblank is what makes DPC send the value again.
#
# The cure is to wait for the switch to finish and then push the current
# framework brightness into the backlight node once more. The node needs two
# different values to actually go through (the backlight class drops writes that
# do not change anything), hence the one-step nudge.
#
# The config change must come *after* the panel: it is validated against the
# panel in use, and the HWC shim sizes the framebuffer from the resulting config.
#
# usage: nx_display.sh main | rear | state
# needs root (sysfs write + `service call`)

LCD=/sys/kernel/lcd_enhance/lcd_state
BL=/sys/class/backlight/panel0-backlight/brightness
BL_MAX=4095

die() { echo "$*" >&2; exit 1; }

[ -w "$LCD" ] || die "cannot write $LCD - run me as root"

screen_state() {
  dumpsys display 2>/dev/null | grep -o 'state [A-Z]*' | head -1 | awk '{print $2}'
}

# lcd_state takes 2 (primary) and 3 (rear) as *requests*, but the dsi bridge
# rewrites the file to 0 (primary) or 1 (rear) once it has programmed the panel.
# Both encodings therefore mean the same panel and both show up on read.
panel_name() {  # $1 = raw lcd_state
  case "$1" in
    0|2) echo "primary panel" ;;
    1|3) echo "rear panel" ;;
    *)   echo "unknown" ;;
  esac
}

# config id for a given resolution, as reported by SurfaceFlinger
config_id() {
  dumpsys display 2>/dev/null \
    | grep -o "DisplayMode{id=[0-9]*, width=$1, height=$2" \
    | head -1 | sed 's/.*id=\([0-9]*\),.*/\1/'
}

set_config() {  # $1 = width, $2 = height
  id=$(config_id "$1" "$2")
  [ -n "$id" ] || die "no display config for ${1}x${2}"

  i=0
  while [ $i -lt 8 ]; do
    service call SurfaceFlinger 1035 i32 "$id" >/dev/null 2>&1
    sleep 1
    if dumpsys display 2>/dev/null | grep -q "real $1 x $2"; then
      return 0
    fi
    i=$((i + 1))
  done
  die "display did not switch to ${1}x${2}"
}

switch_panel() {  # $1 = lcd_state value to request
  echo "$1" > "$LCD" || die "cannot write $LCD"
  sleep 2                 # the bridge logs "completed" ~250 ms later
}

# The brightness the framework believes it has set, 0.0 - 1.0.
display_brightness() {
  dumpsys display 2>/dev/null | sed -n 's/^ *Display Brightness=//p' | head -1
}

# 0.5 -> 2048.  Integer maths only: no bc/awk in Android's sh.
raw_from_float() {  # $1 = 0.0-1.0 string
  f=$1
  case "$f" in ''|*[!0-9.]*) echo 0; return ;; esac
  i=${f%%.*}
  case "$f" in
    *.*) r=${f#*.} ;;
    *)   r=0 ;;
  esac
  r=$(echo "${r}000" | cut -c1-3)
  echo $(( (i * 1000 + r) * BL_MAX / 1000 ))
}

apply_brightness() {  # $1 = raw level 0-4095
  [ "$1" -gt 1 ] || return 0
  # the backlight class drops a write that does not change the value, so step
  # down by one first - and do not go through 0, that would blank the panel
  echo $(( $1 - 1 )) > "$BL" 2>/dev/null
  sleep 1
  echo "$1" > "$BL" 2>/dev/null
}

# Re-send the framework brightness once the driver is done switching. The value
# is read *after* the switch: the framework keeps its intended brightness across
# the panel swap, so it is the authority on what the panel should be showing,
# and it may still be ramping when the switch starts.
restore_brightness() {
  sleep 2                               # let dsi_bridge_enable clear its flag
  raw=$(raw_from_float "$(display_brightness)")
  [ "$raw" -gt 1 ] || return 0          # screen is off, leave it off
  apply_brightness "$raw"
  sleep 1
  cur=$(cat "$BL" 2>/dev/null)
  [ "$cur" = "$raw" ] || apply_brightness "$raw"
}

case "$1" in
  main)
    # Density first: setting it is a configuration change, and the activity
    # relaunch is the slow part. Doing it before the panel moves hides it behind
    # the switch instead of leaving the new panel at the wrong dpi for a second.
    wm density reset
    switch_panel 2
    set_config 1080 2280
    restore_brightness
    ;;

  rear)
    wm density 320
    switch_panel 3
    set_config 720 1520
    restore_brightness
    ;;

  state)
    raw=$(cat "$LCD")
    echo "lcd_state = $raw    ($(panel_name "$raw"))"
    echo "screen    = $(screen_state)"
    echo "brightness= $(display_brightness) framework, $(cat "$BL" 2>/dev/null) backlight"
    wm size
    wm density
    dumpsys SurfaceFlinger 2>/dev/null | grep -m1 activeMode
    ;;

  *)
    echo "usage: $0 main | rear | state" >&2
    exit 2
    ;;
esac

raw=$(cat "$LCD")
echo "ok: $(panel_name "$raw")  lcd_state=$raw  $(wm size | tail -1 | tr -d '\r')  |  $(wm density | tail -1 | tr -d '\r')"
