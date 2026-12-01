#!/system/bin/sh
#
# probe_state.sh - read hwcshim_state[] out of the running composer HAL.
#
# The wrapper cannot log (neither logcat nor stderr accepts its output on this
# device), so it publishes an exported uint64 array instead and root reads it
# straight from the process.
#
# Shell arithmetic is 32-bit here, so every address goes through bc, and bc only
# accepts upper-case hex.

PID=$(pidof android.hardware.graphics.composer@2.3-service)
[ -n "$PID" ] || { echo "composer HAL not running"; exit 1; }

LIB=/vendor/lib64/hw/hwcomposer.qcom.so
BASE=$(grep "$LIB" /proc/$PID/maps | head -1 | cut -d- -f1)
[ -n "$BASE" ] || { echo "shim is not mapped into pid $PID"; exit 1; }

SYM=$(readelf --dyn-syms "$LIB" 2>/dev/null | grep -w hwcshim_state \
      | awk '{print $2}' | sed 's/^0x//' | tr 'a-f' 'A-F')
[ -n "$SYM" ] || { echo "hwcshim_state not exported (wrong module version?)"; exit 1; }

UPPER=$(echo "$BASE" | tr 'a-f' 'A-F')
SKIP=$(printf 'obase=10\nibase=16\n(%s+%s)/8\n' "$UPPER" "$SYM" | bc)

echo "pid=$PID  shim base=0x$UPPER  symbol=0x$SYM"

# -v so that runs of identical words are not collapsed into "*", which would
# shift every later index.
set -- $(dd if=/proc/$PID/mem bs=8 skip="$SKIP" count=80 2>/dev/null \
        | od -v -An -tu8 -w8)

echo "--- load ---"
echo "  ctor=$1  open=$2  hooked=$3  getFunction calls=$4"
echo "  intercepted: desc22=$5 desc64=$6   trampolines: 22=$7 64=$8"
echo "--- display object ---"
echo "  scan offset=${9}  scan hits=${15}  (offset 0 = not found)"
echo "--- resize (what we care about) ---"
echo "  setfb_calls=${10}  setfb_rc=${11}  setmix_calls=${12}  setmix_rc=${13}"
echo "--- watcher ---"
echo "  ticks=${69}  ok=${70}  config=${71}  found_at_open=${72}"
echo "--- sanity ---"
MAGIC=${16}
if [ "$MAGIC" = "1397246285" ]; then
  echo "  magic=SHIM (structure matches)"
else
  echo "  magic=$MAGIC  (expected 1397246285 - module/shim version mismatch)"
fi
