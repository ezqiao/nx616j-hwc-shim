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
#   4. backlight        blank first, restore last, see below
#
# ## The sequence
#
#   1. snapshot  panel + backlight level                    (for rollback)
#   2. request   lcd_state <- 2 or 3                        (registers the swap)
#   3. blank     backlight <- 0                             (screen goes dark)
#   4. density   wm density 320 / reset                     (invisible, dark)
#   5. config    SurfaceFlinger 1035 <- id, verify "real WxH"
#   6. lit       backlight <- snapshot level                (screen comes back)
#
# Steps 2 and 3 are adjacent on purpose. `lcd_state` does not switch anything by
# itself - the store handler only records the request. The panel is really
# swapped inside dsi_panel_set_backlight(), on the call that drives the
# backlight to 0. So writing 0 is both the blank and the switch. Two writes a
# few milliseconds apart look like one event to the user: the screen goes dark,
# and only after the new panel is programmed does it light up again.
#
# Doing the density step while the panel is dark is the reason this helper
# blanks at all. A density change is a configuration change: every activity
# relaunches and relayouts, which is the flash of half-resized widgets you get
# otherwise. Behind a dark panel nobody sees it, and the new panel is never
# shown at the old dpi - the "dpi delay" after switching to the primary panel.
#
# ## Why the backlight is restored by hand
#
# While the driver swaps the panel it sets an internal is_switching flag and
# rejects backlight writes for ~250 ms:
#
#   dsi_panel_set_backlight: it is switching do not need to setbacklight!
#
# If the framework's own restore lands in that window it is swallowed for good:
# the panel is enabled but unlit, and DisplayPowerController has no reason to
# send the value again. That is the "black until you lock and unlock" bug. The
# level written at step 6 is the one snapshotted before anything moved, so it is
# the brightness the user had, not whatever the driver left behind.
#
# ## Rollback
#
# Every step after the snapshot is guarded. A failed write, a config that never
# becomes "real", a Ctrl-C, a killed process - all funnel into one rollback that
# puts the old panel, the old config, the old density and the old backlight
# back. Rollback itself blanks and restores, so it cannot leave the screen dark
# either.
#
# usage: nx_display.sh main | rear | toggle | state | recover
# needs root (sysfs write + `service call`)

LCD=/sys/kernel/lcd_enhance/lcd_state
BL=/sys/class/backlight/panel0-backlight/brightness
BL_MAX=4095

SNAP=/data/local/tmp/nx616j_panel.orig
LOCK=/data/local/tmp/.nx616j_panel.lock

TAG=nx616j-panel

say() { echo "$*"; log -t "$TAG" "$*" 2>/dev/null; }
die() { say "ERROR: $*"; exit 1; }

[ -w "$LCD" ] || die "cannot write $LCD - run me as root"

# ---------------------------------------------------------------- locking
#
# Two taps in a row (or the shortcut plus the app) must not interleave: the
# second run would snapshot a half-switched state and restore it as "original".
# mkdir is atomic on every filesystem this can run on, so it is the lock.
take_lock() {
  i=0
  while [ $i -lt 40 ]; do
    if mkdir "$LOCK" 2>/dev/null; then
      echo $$ > "$LOCK/pid"
      trap 'release_lock' EXIT
      return 0
    fi
    # a leftover lock from a killed run blocks forever otherwise
    pid=$(cat "$LOCK/pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      i=$((i + 1))
      sleep 0.5
      continue
    fi
    say "clearing stale lock (pid=${pid:-none})"
    rm -rf "$LOCK" 2>/dev/null
  done
  die "another switch is already running"
}

release_lock() {
  rm -rf "$LOCK" 2>/dev/null
}

# ---------------------------------------------------------------- queries

screen_state() {
  dumpsys display 2>/dev/null | grep -o 'state [A-Z]*' | head -1 | awk '{print $2}'
}

# lcd_state takes 2 (primary) and 3 (rear) as *requests*, but the dsi bridge
# rewrites the file to 0 (primary) or 1 (rear) once it has programmed the panel.
# Both encodings therefore mean the same panel and both show up on read.
panel_index() {  # -> 0 primary, 1 rear, empty if unknown
  case "$(cat "$LCD" 2>/dev/null)" in
    0|2) echo 0 ;;
    1|3) echo 1 ;;
  esac
}

panel_name() {  # $1 = 0/1
  case "$1" in
    0) echo "primary panel" ;;
    1) echo "rear panel" ;;
    *) echo "unknown" ;;
  esac
}

config_id() {
  dumpsys display 2>/dev/null \
    | grep -o "DisplayMode{id=[0-9]*, width=$1, height=$2" \
    | head -1 | sed 's/.*id=\([0-9]*\),.*/\1/'
}

current_real_size() {
  dumpsys display 2>/dev/null | grep -o 'real [0-9]* x [0-9]*' | head -1
}

# The brightness the framework believes it has set, 0.0 - 1.0.
display_brightness() {
  dumpsys display 2>/dev/null | sed -n 's/^ *Display Brightness=//p' | head -1
}

# ---------------------------------------------------------------- actions

set_config() {  # $1 = width, $2 = height
  id=$(config_id "$1" "$2")
  [ -n "$id" ] || { say "no display config for ${1}x${2}"; return 1; }

  i=0
  while [ $i -lt 8 ]; do
    service call SurfaceFlinger 1035 i32 "$id" >/dev/null 2>&1
    sleep 1
    if [ "$(current_real_size)" = "real $1 x $2" ]; then
      return 0
    fi
    i=$((i + 1))
  done
  say "display did not switch to ${1}x${2} (real: $(current_real_size))"
  return 1
}

# Drives the backlight to 0 and waits until the driver reports the panel it was
# asked for. The second write in each round exists because the backlight class
# drops a write that does not change the value: if the first 0 was swallowed by
# a previous is_switching window, nothing would ever call dsi_panel_switch.
#
# The check is on the *raw* file, not on panel_index(): right after the request
# is written the file reads 3 (rear requested), and panel_index() maps that to
# "rear" - which would declare success before the bridge has done anything. Only
# 0 and 1 mean the driver has finished programming a panel.
blank_and_switch() {  # $1 = target panel index (0/1)
  want=$1
  i=0
  while [ $i -lt 6 ]; do
    echo 0 > "$BL" 2>/dev/null
    sleep 1
    [ "$(cat "$LCD" 2>/dev/null)" = "$want" ] && return 0

    echo 1 > "$BL" 2>/dev/null      # 1/4095 - not visible, but it is a change
    sleep 1
    [ "$(cat "$LCD" 2>/dev/null)" = "$want" ] && return 0
    i=$((i + 1))
  done
  say "panel did not become $(panel_name "$want") (lcd_state=$(cat "$LCD"))"
  return 1
}

set_density() {  # $1 = 0 primary / 1 rear
  if [ "$1" = "1" ]; then
    wm density 320 >/dev/null 2>&1
  else
    wm density reset >/dev/null 2>&1
  fi
}

# Brings the panel back up. Two different values are needed (see above), and the
# write is retried because a single lost write means a dark screen.
light_up() {  # $1 = raw level
  lvl=$1
  [ "$lvl" -ge 2 ] || lvl=2         # never "restore" to black
  i=0
  while [ $i -lt 6 ]; do
    echo $((lvl - 1)) > "$BL" 2>/dev/null
    sleep 0.3
    echo "$lvl" > "$BL" 2>/dev/null
    sleep 0.5
    [ "$(cat "$BL" 2>/dev/null)" = "$lvl" ] && return 0
    i=$((i + 1))
  done
  say "backlight did not take $lvl (is $(cat "$BL" 2>/dev/null)) - forcing a mid level"
  echo 1024 > "$BL" 2>/dev/null
  return 1
}

# ------------------------------------------------------------- the switch
#
# Snapshot, then move. Everything here is written so that a failure at any point
# leaves enough behind (SNAP on disk, CUR_* in memory) to undo it.

CUR_PANEL=
CUR_BL=
CUR_REAL=
SETTLED=0

snapshot() {
  CUR_PANEL=$(panel_index)
  [ -n "$CUR_PANEL" ] || die "cannot read $LCD"

  CUR_BL=$(cat "$BL" 2>/dev/null)
  case "$CUR_BL" in ''|*[!0-9]*) CUR_BL=2048 ;; esac
  [ "$CUR_BL" -ge 2 ] || CUR_BL=2048     # screen was dark; come back readable

  CUR_REAL=$(current_real_size)

  # On disk too: the app can call `recover` if this process is killed outright,
  # where no trap gets a chance to run.
  echo "$CUR_PANEL $CUR_BL" > "$SNAP" 2>/dev/null
  say "snapshot: panel=$(panel_name "$CUR_PANEL") backlight=$CUR_BL ${CUR_REAL:+($CUR_REAL)}"
}

switch_to() {  # $1 = target panel index (0/1)
  target=$1

  if [ "$target" = "$CUR_PANEL" ]; then
    say "already on $(panel_name "$target") - nothing to do"
    SETTLED=1
    return 0
  fi

  if [ "$target" = "1" ]; then want_w=720;  want_h=1520; else want_w=1080; want_h=2280; fi

  # 1) register the swap, 2) go dark (this is what runs the swap)
  echo $((target + 2)) > "$LCD" || return 1
  say "blanking"
  blank_and_switch "$target" || return 1

  # 3) density while nothing is visible
  set_density "$target"
  say "density set"

  # 4) display config, validated against what SurfaceFlinger reports
  set_config "$want_w" "$want_h" || return 1
  say "config ${want_w}x${want_h}"

  # 5) the driver needs a moment to clear is_switching before it accepts light
  sleep 1
  say "lighting up at $CUR_BL"
  light_up "$CUR_BL" || return 1

  SETTLED=1
  return 0
}

rollback() {
  [ "$SETTLED" = "1" ] && return 0
  [ -n "$CUR_PANEL" ] || return 0
  say "rolling back to $(panel_name "$CUR_PANEL") / density / backlight=$CUR_BL"

  keep=$CUR_PANEL
  keep_bl=$CUR_BL

  if [ "$(cat "$LCD" 2>/dev/null)" = "$keep" ]; then
    # The panel never moved (or `recover` ran on a screen that is only dark):
    # swapping it again would be a second pointless flash, so just put the
    # density, the config and the light back.
    say "panel already correct, restoring the rest"
    set_density "$keep"
    if [ "$keep" = "1" ]; then set_config 720 1520 2>/dev/null
    else set_config 1080 2280 2>/dev/null; fi
    light_up "$keep_bl" >/dev/null 2>&1
    SETTLED=1
    say "rollback done: $(panel_name "$(panel_index)") lcd_state=$(cat "$LCD")"
    return 0
  fi

  # Otherwise re-run the normal sequence toward the old panel: going back
  # through the same path is what guarantees it is actually programmed and
  # lit, instead of trusting four independent writes to land.
  echo $((keep + 2)) > "$LCD" 2>/dev/null
  blank_and_switch "$keep" >/dev/null 2>&1
  set_density "$keep"
  if [ "$keep" = "1" ]; then set_config 720 1520 >/dev/null 2>&1
  else set_config 1080 2280 >/dev/null 2>&1; fi
  sleep 1
  light_up "$keep_bl" >/dev/null 2>&1
  SETTLED=1
  say "rollback done: $(panel_name "$(panel_index)") lcd_state=$(cat "$LCD")"
}

on_exit() {  # $1 = exit status of the command that ended the script
  rollback
  release_lock
  exit "${1:-1}"
}

# -------------------------------------------------------------- commands

cmd_switch() {  # $1 = 0 / 1
  take_lock
  trap 'on_exit $?' EXIT INT TERM HUP
  snapshot
  if ! switch_to "$1"; then
    say "switch failed"
    rollback
    say "state: $(panel_name "$(panel_index)") $(current_real_size) bl=$(cat "$BL")"
    exit 1
  fi
  say "done: $(panel_name "$(panel_index)") $(current_real_size) $(wm density | tail -1 | tr -d '\r')"
}

cmd_recover() {
  take_lock
  trap 'on_exit $?' EXIT INT TERM HUP
  # No snapshot of its own: this is what runs when the last process died
  # between blanking and lighting up, so the file on disk is the authority.
  if [ -f "$SNAP" ]; then
    read p b < "$SNAP" 2>/dev/null
  fi
  case "$p" in 0|1) ;; *) p=$(panel_index) ;; esac
  case "$b" in ''|*[!0-9]*) b=2048 ;; esac
  [ "$b" -ge 2 ] || b=2048

  CUR_PANEL=$p
  CUR_BL=$b
  SETTLED=0
  say "recover to $(panel_name "$p") backlight=$b"
  rollback
  say "recovered: $(panel_name "$(panel_index)") bl=$(cat "$BL")"
}

case "$1" in
  main)    cmd_switch 0 ;;
  rear)    cmd_switch 1 ;;
  toggle)
    cur=$(panel_index)
    [ -n "$cur" ] || die "cannot read $LCD"
    if [ "$cur" = "1" ]; then cmd_switch 0; else cmd_switch 1; fi
    ;;
  state)
    raw=$(cat "$LCD")
    echo "lcd_state = $raw    ($(panel_name "$(panel_index)"))"
    echo "screen    = $(screen_state)"
    echo "brightness= $(display_brightness) framework, $(cat "$BL" 2>/dev/null) backlight"
    wm size
    wm density
    dumpsys SurfaceFlinger 2>/dev/null | grep -m1 activeMode
    ;;
  recover)
    cmd_recover
    ;;
  *)
    echo "usage: $0 main | rear | toggle | state | recover" >&2
    exit 2
    ;;
esac

case "$1" in
  main|rear|toggle|recover)
    raw=$(cat "$LCD")
    echo "ok: $(panel_name "$(panel_index)")  lcd_state=$raw  $(wm size | tail -1 | tr -d '\r')  |  $(wm density | tail -1 | tr -d '\r')  |  bl=$(cat "$BL" 2>/dev/null)"
    ;;
esac
