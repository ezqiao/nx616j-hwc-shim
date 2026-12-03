#!/system/bin/sh
#
# nx_display.sh - switch between the two physical panels of the Nubia X (NX616J)
#                 on LineageOS 22.2, keeping resolution and density in sync.
#
# LineageOS ships no front-end for the rear panel. Four things have to move:
#
#   1. panel request   /sys/kernel/lcd_enhance/lcd_state
#                      2 = primary panel, 3 = rear panel   (0/1 are rejected)
#   2. display mode    SurfaceFlinger transaction 1035 <config id>
#                      config 0 = 1080x2280@60 (primary), 1 = 720x1520@68 (rear)
#   3. density         440 for the primary panel, 320 for the rear (its own dpi)
#   4. backlight       0 while the above happens, the user's level afterwards
#
# ## Who actually swaps the panel
#
# Not the backlight. The write to lcd_state only stores the request in
# `lcd_states`; the bridge is reprogrammed inside dsi_panel_switch(), which the
# kernel reaches from dsi_display_enable() when the display comes up in a mode
# flagged DSI_MODE_FLAG_DMS - i.e. exactly when SurfaceFlinger switches to the
# 720x1520 mode. So the real switch is step 2, and step 1 has to be in place
# before it.
#
# While `lcd_states` holds a request (2/3) the kernel drops every backlight
# write:
#
#   dsi_panel_set_backlight: it is switching do not need to setbacklight!
#
# Two consequences the sequence below is built around:
#
#   * blanking has to happen *before* the request, not after it - after the
#     request the backlight is frozen until the mode switch completes;
#   * light_up() must not run until dsi_panel_switch() has finished, and it must
#     verify the read-back, because the write is silently dropped otherwise.
#
# A finished switch shows up as lcd_state 0 (primary) or 1 (rear). 2/3 mean
# "request pending"; the value only settles once the mode switch ran.
#
# ## The black window
#
#   1. snapshot  panel, backlight, density                 (for rollback)
#   2. blank     backlight <- 0                            screen goes dark
#   3. density   wm density 320 / reset                    invisible, dark
#   4. request   lcd_state <- 2 or 3
#   5. mode      SurfaceFlinger 1035 <- id, wait for 0/1    panel really swaps
#   6. lit       backlight <- snapshot level
#
# Step 3 sits inside the dark window on purpose: a density change is a
# configuration change, every activity relaunches and relayouts, and doing that
# in front of the user is the flash of half-resized widgets (and the "dpi delay")
# this helper exists to hide.
#
# ## Rollback
#
# Every step after the snapshot is guarded. A failed write, a mode that never
# settles, a Ctrl-C, a killed process - all funnel into one rollback that puts
# the old panel, the old mode, the old density and the old backlight back.
# Rollback re-runs the same forward path (request -> mode -> light), so the
# screen cannot be left dark.
#
# usage: nx_display.sh main | rear | toggle | state | recover
# needs root (sysfs write + `service call`)

# The driver clamps the level it is given (4095 reads back as 4005, or 3895 after
# a reboot). A clamp is a success - a dropped write is not - so every check below
# allows this much slack.
TOL=320

LCD=/sys/kernel/lcd_enhance/lcd_state
BL=/sys/class/backlight/panel0-backlight/brightness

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
  while [ $i -lt 8 ]; do
    if mkdir "$LOCK" 2>/dev/null; then
      echo $$ > "$LOCK/pid"
      # covers the window between the lock and cmd_switch's own trap
      trap 'release_lock' EXIT INT TERM HUP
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

# The raw value: 0 primary / 1 rear are settled, 2 primary / 3 rear are
# requests the bridge has not consumed yet.
raw_state() { cat "$LCD" 2>/dev/null | tr -d ' \r\n'; }

settled() {  # 0 or 1?
  case "$(raw_state)" in 0|1) return 0 ;; esac
  return 1
}

panel_index() {  # -> 0 primary, 1 rear, empty if unknown
  case "$(raw_state)" in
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

config_id() {  # $1 = width, $2 = height -> SurfaceFlinger config id
  dumpsys display 2>/dev/null \
    | grep -o "DisplayMode{id=[0-9]*, width=$1, height=$2" \
    | head -1 | sed 's/.*id=\([0-9]*\),.*/\1/'
}

current_real_size() {
  dumpsys display 2>/dev/null | grep -o 'real [0-9]* x [0-9]*' | head -1
}

density_now() {
  wm density 2>/dev/null | sed -n 's/.*Override density: //p' | tr -d '\r'
}

# The brightness the framework believes it has set, 0.0 - 1.0.
display_brightness() {
  dumpsys display 2>/dev/null | sed -n 's/^ *Display Brightness=//p' | head -1
}

# ---------------------------------------------------------------- actions

# SurfaceFlinger 1035 is a display *mode* change. That is what makes the kernel
# disable/re-enable the display in the DMS mode and run dsi_panel_switch().
# Returns only once lcd_state proves the bridge finished (0/1, not 2/3).
set_mode() {  # $1 = target panel index (0/1)
  want=$1
  if [ "$want" = "1" ]; then w=720; h=1520; else w=1080; h=2280; fi

  id=$(config_id "$w" "$h")
  [ -n "$id" ] || id=$want          # config ids are stable on this panel set

  i=0
  while [ $i -lt 4 ]; do
    service call SurfaceFlinger 1035 i32 "$id" >/dev/null 2>&1
    j=0
    while [ $j -lt 22 ]; do         # ~4.4 s per attempt
      [ "$(raw_state)" = "$want" ] && return 0
      sleep 0.2
      j=$((j + 1))
    done
    i=$((i + 1))
  done
  say "panel did not settle on $(panel_name "$want") (lcd_state=$(raw_state), $(current_real_size))"
  return 1
}

set_density() {  # $1 = 0 primary / 1 rear
  if [ "$1" = "1" ]; then
    wm density 320 >/dev/null 2>&1
  else
    wm density reset >/dev/null 2>&1
  fi
}

# Has to run while lcd_state still holds 0/1 - afterwards the kernel ignores
# backlight writes until the switch completes.
blank() {
  i=0
  while [ $i -lt 6 ]; do
    echo 0 > "$BL" 2>/dev/null
    sleep 0.15
    [ "$(cat "$BL" 2>/dev/null | tr -d ' \r\n')" = "0" ] && return 0
    sleep 0.2
    i=$((i + 1))
  done
  say "backlight did not blank (is $(cat "$BL" 2>/dev/null))"
  return 1
}

# The framework caches its own brightness and never resends it after a display
# reconfigure; its idea of the level is what the panel should end up at.
fw_raw() {
  fw=$(display_brightness)
  case "$fw" in ''|*[!0-9.]*) return 1 ;; esac
  awk -v b="$fw" 'BEGIN { printf "%d", b * 4095 + 0.5 }' 2>/dev/null
}

# Brings the panel back up, verified. The comparison has to be fuzzy: max_brightness
# says 4095, but the driver clamps what it is given (4005 in one boot, 3895 in
# another), so a strict read-back check retries forever and then "falls back" to
# an unrelated level - which is how an earlier version left the screen at 1024.
light_up() {  # $1 = raw level
  lvl=$1
  [ "$lvl" -ge 2 ] || lvl=2         # never "restore" to black
  i=0
  while [ $i -lt 6 ]; do
    got=$(cat "$BL" 2>/dev/null | tr -d ' \r\n')
    case "$got" in ''|*[!0-9]*) got=0 ;; esac
    d=$((got - lvl)); [ $d -lt 0 ] && d=$((-d))
    [ $d -le $TOL ] && return 0
    echo "$lvl" > "$BL" 2>/dev/null
    sleep 0.2
    i=$((i + 1))
  done
  say "backlight did not take $lvl (is $(cat "$BL" 2>/dev/null))"
  return 1
}

# ------------------------------------------------------------- the switch
#
# Snapshot, then move. Everything here is written so that a failure at any point
# leaves enough behind (SNAP on disk, CUR_* in memory) to undo it.

CUR_PANEL=
CUR_BL=
CUR_REAL=
CUR_DENSITY=
SETTLED=0

snapshot() {
  # A previous run may have died between the request and the mode switch. The
  # request alone blocks the backlight, so settle it first - otherwise `blank`
  # below is a no-op and the "dark window" never starts.
  if ! settled; then
    pending=$(panel_index)
    say "lcd_state=$(raw_state) is a pending request - settling $(panel_name "$pending") first"
    set_mode "$pending" || die "cannot settle a pending panel request"
  fi

  CUR_PANEL=$(panel_index)
  [ -n "$CUR_PANEL" ] || die "cannot read $LCD"

  CUR_BL=$(cat "$BL" 2>/dev/null | tr -d ' \r\n')
  case "$CUR_BL" in ''|*[!0-9]*) CUR_BL=2048 ;; esac
  [ "$CUR_BL" -ge 2 ] || CUR_BL=2048     # screen was dark; come back readable

  CUR_REAL=$(current_real_size)
  CUR_DENSITY=$(density_now)

  # On disk too: the app can call `recover` if this process is killed outright,
  # where no trap gets a chance to run.
  echo "$CUR_PANEL $CUR_BL" > "$SNAP" 2>/dev/null
  say "snapshot: panel=$(panel_name "$CUR_PANEL") backlight=$CUR_BL ${CUR_REAL:+($CUR_REAL)} density=${CUR_DENSITY:-physical}"
}

switch_to() {  # $1 = target panel index (0/1)
  target=$1

  if [ "$target" = "$CUR_PANEL" ] && settled; then
    say "already on $(panel_name "$target") - nothing to do"
    SETTLED=1
    return 0
  fi

  # 1) dark, while the backlight still accepts writes
  say "blanking"
  blank || return 1

  # 2) density while nothing is visible
  set_density "$target"
  say "density set"

  # 3) register the swap, then make SurfaceFlinger bring the display up in the
  #    other mode - that is the call that reprograms the bridge
  echo $((target + 2)) > "$LCD" || return 1
  say "requesting $(panel_name "$target")"
  set_mode "$target" || return 1
  say "panel=$(panel_name "$target") lcd_state=$(raw_state)"

  # 4) light the new panel. The framework usually restores the level by itself
  #    as the new display comes up; writing over that animation is what makes a
  #    switch look like two flashes, so wait for it and only correct if needed.
  lvl=$(fw_raw)
  case "$lvl" in ''|*[!0-9]*) lvl=$CUR_BL ;; esac
  d=$((lvl - CUR_BL)); [ $d -lt 0 ] && d=$((-d))
  if [ $d -gt $TOL ]; then
    # the framework is about to animate to a different level: let it land first
    i=0
    while [ $i -lt 6 ]; do
      [ "$(cat "$BL" 2>/dev/null | tr -d ' \r\n')" != "0" ] && break
      sleep 0.08
      i=$((i + 1))
    done
    sleep 0.3
  fi
  say "lighting up at $lvl"
  light_up "$lvl" || return 1

  SETTLED=1
  return 0
}

rollback() {
  [ "$SETTLED" = "1" ] && return 0
  [ -n "$CUR_PANEL" ] || return 0
  say "rolling back to $(panel_name "$CUR_PANEL") / density=${CUR_DENSITY:-physical} / backlight=$CUR_BL"

  keep=$CUR_PANEL
  keep_bl=$CUR_BL

  if [ "$(raw_state)" = "$keep" ]; then
    # The panel never moved (or this runs on a screen that is only dark):
    # switching again would be a second pointless flash.
    say "panel already settled - restoring density and light only"
    set_density "$keep"
    sleep 0.5          # let the framework's own brightness animation land
    lvl=$(fw_raw); case "$lvl" in ''|*[!0-9]*) lvl=$keep_bl ;; esac
    light_up "$lvl" >/dev/null 2>&1
    SETTLED=1
    say "rollback done: $(panel_name "$(panel_index)") lcd_state=$(raw_state) $(current_real_size) bl=$(cat "$BL" 2>/dev/null)"
    return 0
  fi

  # Otherwise go through the forward path: request -> mode -> density -> light.
  # Writing the panel back is not enough (the request only *asks*), and trusting
  # four independent writes to land is how the screen ends up dark.
  echo $((keep + 2)) > "$LCD" 2>/dev/null
  set_mode "$keep" >/dev/null 2>&1 || say "rollback: mode did not settle ($(raw_state))"
  set_density "$keep"
  sleep 0.5            # let the framework's own brightness animation land
  lvl=$(fw_raw); case "$lvl" in ''|*[!0-9]*) lvl=$keep_bl ;; esac
  light_up "$lvl" >/dev/null 2>&1
  SETTLED=1
  say "rollback done: $(panel_name "$(panel_index)") lcd_state=$(raw_state) $(current_real_size) bl=$(cat "$BL" 2>/dev/null)"
}

on_exit() {  # $1 = exit status of the command that ended the script
  rc=$1
  trap - EXIT INT TERM HUP
  rollback
  release_lock
  exit "${rc:-1}"
}

# -------------------------------------------------------------- commands

cmd_switch() {  # $1 = 0 / 1
  take_lock
  trap 'on_exit $?' EXIT
  trap 'on_exit 130' INT TERM HUP
  snapshot
  if ! switch_to "$1"; then
    say "switch failed"
    rollback
    say "state: $(panel_name "$(panel_index)") $(current_real_size) bl=$(cat "$BL" 2>/dev/null)"
    exit 1
  fi
  say "done: $(panel_name "$(panel_index)") $(current_real_size) density=$(density_now)"
}

cmd_recover() {
  take_lock
  trap 'on_exit $?' EXIT
  trap 'on_exit 130' INT TERM HUP
  # No snapshot of its own: this is what runs when the last process died between
  # blanking and lighting up, so the file on disk is the authority.
  if [ -f "$SNAP" ]; then
    read p b < "$SNAP" 2>/dev/null
  fi
  case "$p" in 0|1) ;; *) p=$(panel_index) ;; esac
  case "$b" in ''|*[!0-9]*) b=2048 ;; esac
  [ "$b" -ge 2 ] || b=2048

  CUR_PANEL=$p
  CUR_BL=$b
  CUR_DENSITY=$(density_now)
  SETTLED=0
  say "recover to $(panel_name "$p") backlight=$b"
  rollback
  say "recovered: $(panel_name "$(panel_index)") lcd_state=$(raw_state) bl=$(cat "$BL" 2>/dev/null)"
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
    echo "lcd_state = $(raw_state)    (settled: $(settled && echo yes || echo 'pending request'))"
    echo "panel     = $(panel_name "$(panel_index)")"
    echo "screen    = $(screen_state)"
    echo "brightness= $(display_brightness) framework, $(cat "$BL" 2>/dev/null) backlight"
    echo "size      = $(current_real_size)"
    wm density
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
    echo "ok: $(panel_name "$(panel_index)")  lcd_state=$(raw_state)  $(wm size | tail -1 | tr -d '\r')  |  $(wm density | tail -1 | tr -d '\r')  |  bl=$(cat "$BL" 2>/dev/null)"
    ;;
esac
