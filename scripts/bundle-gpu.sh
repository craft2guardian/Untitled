#!/usr/bin/env bash
# Puts the experimental 3D GPU libraries (Documentation/GPU.md) into an app
# bundle, so the app needs nothing from the build folder or Homebrew:
#   Contents/Frameworks          virglrenderer, libepoxy, the Vulkan loader,
#                                KosmicKrisp and SPIRV-Tools
#   Contents/Resources/gpu       the Vulkan driver manifest
#   Contents/Resources/gpu/guest the guest setup script, shared with the VM
# scripts/build.sh runs it when HYPERVISOR_GPU=1. The caller signs the app.
#
# Use: scripts/bundle-gpu.sh APP
# The libraries come from scripts/build-kosmickrisp.sh run with
# HYPERVISOR_GPU_EXPERIMENTAL=1; override them with GPU_VIRGL, GPU_DRIVER,
# GPU_LOADER, GPU_EPOXY and GPU_SPIRV.
set -euo pipefail

APP="$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TP="${HYPERVISOR_ROOT:-$ROOT}/build/third_party"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
VIRGL="${GPU_VIRGL:-$TP/prefix-kk13-exp/lib/libvirglrenderer.1.dylib}"
DRIVER="${GPU_DRIVER:-$TP/prefix-kk-exp/lib/libvulkan_kosmickrisp.dylib}"
LOADER="${GPU_LOADER:-$TP/prefix-kk-exp/lib/libvulkan.1.dylib}"
EPOXY="${GPU_EPOXY:-$TP/prefix/lib/libepoxy.0.dylib}"
SPIRV="${GPU_SPIRV:-/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools.dylib}"

for f in "$VIRGL" "$DRIVER" "$LOADER" "$EPOXY" "$SPIRV"; do
    [ -f "$f" ] || {
        echo "error: $f is missing. Build the GPU libraries first:" >&2
        echo "  HYPERVISOR_GPU_EXPERIMENTAL=1 scripts/build-kosmickrisp.sh" >&2
        exit 1
    }
done

LIB="$APP/Contents/Frameworks"
RES="$APP/Contents/Resources/gpu"
mkdir -p "$LIB" "$RES/guest"
cp -L "$VIRGL" "$LIB/libvirglrenderer.1.dylib"
cp -L "$DRIVER" "$LIB/libvulkan_kosmickrisp.dylib"
cp -L "$LOADER" "$LIB/libvulkan.1.dylib"
cp -L "$EPOXY" "$LIB/libepoxy.0.dylib"
cp -L "$SPIRV" "$LIB/libSPIRV-Tools.dylib"
chmod u+w "$LIB"/*.dylib
cp "$ROOT/scripts/guest/gpu-setup.sh" "$ROOT/scripts/guest/desktop-feel-test.sh" "$RES/guest/"
# The loader takes library_path relative to the manifest's own folder.
cat > "$RES/kosmickrisp_icd.json" <<JSON
{
    "ICD": {
        "api_version": "1.4.363",
        "library_path": "../../Frameworks/libvulkan_kosmickrisp.dylib"
    },
    "file_format_version": "1.0.1"
}
JSON

for lib in "$LIB"/*.dylib; do
    install_name_tool -id "@rpath/$(basename "$lib")" "$lib" 2>/dev/null
    # Point every library we bundle at its neighbour.
    otool -L "$lib" | awk 'NR > 1 { print $1 }' | while read -r dep; do
        name="$(basename "$dep")"
        if [ "$name" != "$(basename "$lib")" ] && [ -f "$LIB/$name" ]; then
            install_name_tool -change "$dep" "@loader_path/$name" "$lib" 2>/dev/null
        fi
    done
    otool -l "$lib" | awk '/LC_RPATH/ { r = 1 } r && $1 == "path" { print $2; r = 0 }' | while read -r path; do
        install_name_tool -delete_rpath "$path" "$lib" 2>/dev/null
    done
    left="$(otool -L "$lib" | awk 'NR > 1 { print $1 }' | grep -vE '^(/usr/lib/|/System/|@loader_path/|@rpath/'"$(basename "$lib")"'$)' || true)"
    [ -z "$left" ] || { echo "error: $(basename "$lib") still needs $left" >&2; exit 1; }
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$lib"
done
echo "GPU libraries added to $APP"
