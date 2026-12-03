#!/bin/sh
#
# app/build.sh - assemble the companion app with the SDK command line tools.
#
# Gradle is deliberately not used: the app is one activity, and pulling an
# Android Gradle plugin plus a Gradle distribution into CI would cost more time
# than the whole build below. aapt2 -> javac -> d8 -> apksigner is the same
# pipeline AGP runs internally.
#
# Requires ANDROID_HOME (or ANDROID_SDK_ROOT) with build-tools and one platform.
# The signing key lives in app/keystore/release.jks; override the password with
# KS_PASS if you re-key it.

set -eu

VERSION="1.5"
VERSION_CODE="6"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK" ] || { echo "ANDROID_HOME is not set" >&2; exit 1; }

BT="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1 || true)"
PLATFORM="$(ls -d "$SDK"/platforms/android-* 2>/dev/null | sort -V | tail -1 || true)"
[ -n "$BT" ] && [ -d "$BT" ] || { echo "no build-tools under $SDK" >&2; exit 1; }
[ -n "$PLATFORM" ] && [ -d "$PLATFORM" ] || { echo "no platform under $SDK" >&2; exit 1; }

AJAR="$PLATFORM/android.jar"
OUT="app/build"
KS="app/keystore/release.jks"

echo "build-tools: $BT"
echo "platform:    $PLATFORM"

[ -f "$KS" ] || { echo "missing signing key: $KS" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/flat" "$OUT/gen" "$OUT/classes" "$OUT/assets"

# the panel switch helper is shipped inside the apk, straight from tools/
cp tools/nx_display.sh "$OUT/assets/nx_display.sh"

echo "== aapt2 compile"
"$BT/aapt2" compile --dir app/res -o "$OUT/flat/res.zip"

echo "== aapt2 link"
"$BT/aapt2" link \
  -o "$OUT/base.apk" \
  -I "$AJAR" \
  --manifest app/AndroidManifest.xml \
  -A "$OUT/assets" \
  --java "$OUT/gen" \
  --min-sdk-version 26 \
  --target-sdk-version 34 \
  --version-code "$VERSION_CODE" \
  --version-name "$VERSION" \
  -R "$OUT/flat/res.zip" \
  --auto-add-overlay

echo "== javac"
find app/src "$OUT/gen" -name '*.java' > "$OUT/sources.txt"
javac -source 8 -target 8 -Xlint:-options -nowarn \
  -classpath "$AJAR" \
  -d "$OUT/classes" \
  @"$OUT/sources.txt"

echo "== d8"
find "$OUT/classes" -name '*.class' > "$OUT/classes.txt"
"$BT/d8" --lib "$AJAR" --min-api 26 --output "$OUT" @"$OUT/classes.txt"

echo "== package"
cp "$OUT/base.apk" "$OUT/unsigned.apk"
( cd "$OUT" && zip -q unsigned.apk classes.dex && unzip -l unsigned.apk | tail -3 )

"$BT/zipalign" -f 4 "$OUT/unsigned.apk" "$OUT/aligned.apk"

echo "== sign"
"$BT/apksigner" sign \
  --ks "$KS" \
  --ks-key-alias nx616j \
  --ks-pass "pass:${KS_PASS:-nx616j-panel}" \
  --key-pass "pass:${KS_PASS:-nx616j-panel}" \
  --out "$OUT/nx616j-panel-$VERSION.apk" \
  "$OUT/aligned.apk"

"$BT/apksigner" verify --print-certs "$OUT/nx616j-panel-$VERSION.apk"
ls -l "$OUT/nx616j-panel-$VERSION.apk"
