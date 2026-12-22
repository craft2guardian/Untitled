#!/usr/bin/env bash
# Build HYPERVISOR and hvctl, sign them with the virtualization entitlement,
# and assemble build/HYPERVISOR.app.
#
#   scripts/build.sh            # release build
#   CONFIG=debug scripts/build.sh
#   HYPERVISOR_GPU=1 scripts/build.sh   # with the experimental 3D GPU libraries
#                                       # (build them with build-kosmickrisp.sh)
#   SIGN_IDENTITY="Developer ID Application: ..." scripts/build.sh
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"   # "-" = ad-hoc
ENTITLEMENTS="Resources/HYPERVISOR.entitlements"
APP_ENTITLEMENTS="$ENTITLEMENTS"
GPU="${HYPERVISOR_GPU:-0}"
# Library validation accepts only libraries signed by the app's own team. An
# ad-hoc signature has no team, so an ad-hoc GPU build needs an exception. It
# covers this app only; the normal build and signed builds do not get it.
if [[ "$GPU" == 1 && "$SIGN_IDENTITY" == "-" ]]; then
  APP_ENTITLEMENTS="Resources/HYPERVISOR-GPU.entitlements"
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: building the macOS app requires macOS." >&2; exit 1
fi
if [[ "$(uname -m)" != "arm64" ]]; then
  echo "warning: host is $(uname -m); ARM64 guests need Apple silicon." >&2
fi

swift build -c "$CONFIG" --arch arm64
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"

# Without the entitlement VZVirtualMachine.isSupported is false and start fails.
codesign --force --sign "$SIGN_IDENTITY" --entitlements "$ENTITLEMENTS" --timestamp=none "$BIN/hvctl"

APP="build/HYPERVISOR.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN/HYPERVISOR" "$APP/Contents/MacOS/HYPERVISOR"
if [[ "$GPU" == 1 ]]; then
  SIGN_IDENTITY="$SIGN_IDENTITY" scripts/bundle-gpu.sh "$APP"
fi
codesign --force --sign "$SIGN_IDENTITY" --entitlements "$APP_ENTITLEMENTS" --timestamp=none --options runtime "$APP"

mkdir -p build
cp "$BIN/hvctl" build/hvctl
codesign --verify --strict "$APP"
echo "Built $APP and build/hvctl ($CONFIG, signed with identity '$SIGN_IDENTITY')"
codesign -d --entitlements - build/hvctl 2>/dev/null | grep -q virtualization && echo "Entitlement present."
