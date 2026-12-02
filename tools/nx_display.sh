#!/system/bin/sh
#
# nx_display.sh - switch between the two physical panels of the Nubia X (NX616J)
#                 on LineageOS 22.2, keeping resolution and density in sync.
#
# LineageOS ships no front-end for the rear panel. Three things have to move:
#
#   1. panel routing   /sys/kernel/lcd_enhance/lcd_state
#                      2 = primary panel, 3 = rear panel   (0/1/4 are rejected)
#                      The store handler switches the dsi panel itself, about
#                      200 ms later:
#                        [ZtemtDisp] [lcd_state_store] lcd_state value = 3
#                        dsi_panel_switch Panel switching switch_panel_resource =1
#                        [dsi_bridge_enable] switch to second panel completed
#                      No blanking needed. An earlier version of this script
#                      cycled the screen off and on around the write, which also
#                      dropped the user on the keyguard after every switch - it
#                      turns out the write alone is enough.
#                      Afterwards the driver rewrites the file to 0 (primary) or
#                      1 (rear), so a read-back says "applied", not "requested".
#   2. display config  SurfaceFlinger transaction 1035 <config id>
#                      config 0 = 1080x2280@60 (primary), 1 = 720x1520@68 (rear)
#                      `cmd display set-user-preferred-display-mode` only records
#                      a preference here and does not reach SurfaceFlinger; the
#                      transaction above is what actually reconfigures the pipe.
#   3. density         440 for the primary panel, 320 for the rear (its own dpi)
#
# The config must come *after* the panel: it is validated against the panel in
# use, and the HWC shim sizes the framebuffer from the resulting config.
#
# usage: nx_display.sh main | rear | state
# needs root (sysfs write + `service call`)

LCD=/sys/kernel/lcd_enhance/lcd_state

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
  sleep 2                 # the bridge logs "completed" ~200 ms later
}

case "$1" in
  main)
    switch_panel 2
    set_config 1080 2280
    sleep 1
    wm density reset
    ;;

  rear)
    switch_panel 3
    set_config 720 1520
    sleep 1
    wm density 320
    ;;

  state)
    raw=$(cat "$LCD")
    echo "lcd_state = $raw    ($(panel_name "$raw"))"
    echo "screen    = $(screen_state)"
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
