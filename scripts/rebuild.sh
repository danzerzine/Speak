#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Ensure xcodeproj is up to date, with the package versions from Package.swift
python3 scripts/sync-packages.py
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate >/dev/null
fi

# External Xcode fallback when active developer dir is CommandLineTools.
if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version >/dev/null 2>&1; then
  for dev in /Volumes/*/Xcode/Xcode*.app/Contents/Developer; do
    if [[ -d "$dev" ]]; then
      export DEVELOPER_DIR="$dev"
      break
    fi
  done
fi

# Offload DerivedData and SwiftPM caches to external SSD when mounted.
CACHE_FLAGS=()
if [[ -z "${SPEAK_LOCAL_BUILD:-}" && -d /Volumes/250GB-SSD-DATA && -w /Volumes/250GB-SSD-DATA ]]; then
  CACHE_ROOT="/Volumes/250GB-SSD-DATA/cache/Speak"
  DERIVED_DATA="$CACHE_ROOT/DerivedData"
  mkdir -p "$DERIVED_DATA" "$CACHE_ROOT/SourcePackages" "$CACHE_ROOT/swiftpm-cache"
  CACHE_FLAGS=(
    -clonedSourcePackagesDirPath "$CACHE_ROOT/SourcePackages"
    -packageCachePath "$CACHE_ROOT/swiftpm-cache"
  )
else
  DERIVED_DATA="build"
fi

# Build. Release keeps dictated text out of Speak.log (only its length is
# logged); CONFIG=Debug ./scripts/rebuild.sh logs the text for debugging. -O makes
# FluidAudio's term rescoring ~5x faster (≈60 ms instead of ≈290 ms per phrase).
# Background priority and half the cores keep the Mac usable while it builds;
# incremental, so the packages compile once. CLEAN=1 forces a full rebuild.
CONFIG="${CONFIG:-Release}"
JOBS=$(( $(sysctl -n hw.ncpu) / 2 ))
ACTIONS="build"
if [[ -n "${CLEAN:-}" ]]; then ACTIONS="clean build"; fi
taskpolicy -b xcodebuild -project Speak.xcodeproj -scheme Speak -configuration "$CONFIG" \
  -derivedDataPath "$DERIVED_DATA" ${CACHE_FLAGS[@]+"${CACHE_FLAGS[@]}"} -jobs "$JOBS" \
  SWIFT_OPTIMIZATION_LEVEL=-O \
  $ACTIONS 2>&1 | tail -5

# Quit the running app only after a successful build (HoldSpeak is the name before Speak!).
pkill -x Speak 2>/dev/null || true
pkill -x HoldSpeak 2>/dev/null || true

APP_SRC="$DERIVED_DATA/Build/Products/$CONFIG/Speak.app"
APP_DST="/Applications/Speak.app"

rm -rf "$APP_DST" /Applications/HoldSpeak.app
cp -R "$APP_SRC" "$APP_DST"

# Sign with persistent self-signed identity so TCC grants survive rebuilds.
# Falls back to ad-hoc if the cert isn't installed.
# Hardened Runtime (no DYLD_* injection into a process holding microphone and
# Accessibility) plus the app's entitlements, which a plain re-sign would drop:
# under Hardened Runtime the microphone needs com.apple.security.device.audio-input.
sign_app() {
  codesign --force --deep --options runtime --sign "$1" "$2"
  codesign --force --options runtime --entitlements Resources/HoldSpeak.entitlements --sign "$1" "$2"
}

IDENTITY="HoldSpeak Dev (self-signed)"
if security find-identity -v -p codesigning login.keychain-db 2>/dev/null | grep -q "$IDENTITY"; then
  sign_app "$IDENTITY" "$APP_DST"
else
  echo "Note: run scripts/setup-signing.sh once for persistent TCC grants."
  sign_app - "$APP_DST"
fi

echo "Installed to $APP_DST"
open "$APP_DST"
