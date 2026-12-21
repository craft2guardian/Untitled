#!/bin/bash
# Builds the KosmicKrisp variant of the GPU stack (Documentation/GPU.md,
# stage 5) into build/third_party/prefix-kk, next to the MoltenVK one:
#
#   KosmicKrisp     Mesa's Vulkan driver for Metal (an ICD, Vulkan 1.4)
#   Vulkan loader   Khronos Vulkan-Loader and Vulkan-Headers, to load it
#   virglrenderer   the patched krunkit fork, linked to the loader instead
#                   of MoltenVK (-Dvulkan-library=vulkan)
#
# Run scripts/build-venus-deps.sh first: it fetches and patches the fork and
# builds libepoxy. Needs Homebrew's llvm, libclc, spirv-llvm-translator,
# spirv-tools and cmake (KosmicKrisp's own build requirements); this script
# checks for them and does not install anything outside build/third_party.
#
# Use: HYPERVISOR_VIRGL_LIBRARY=build/third_party/prefix-kk/lib/libvirglrenderer.dylib
#      VK_DRIVER_FILES=build/third_party/prefix-kk/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json
set -euo pipefail

ROOT="${HYPERVISOR_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
TP="$ROOT/build/third_party"
SRC="$TP/src"
PREFIX="$TP/prefix"          # MoltenVK variant (libepoxy comes from here)
KK="$TP/prefix-kk"
VENV="$TP/venv-kk"

MESA_TAG="mesa-26.3.2"
VULKAN_TAG="v1.4.372"

step() { printf '\n== %s\n' "$*"; }

step "requirements"
[ -d "$SRC/virgl-krunkit" ] && [ -f "$PREFIX/lib/pkgconfig/epoxy.pc" ] || {
    echo "run scripts/build-venus-deps.sh first"; exit 1; }
missing=()
for formula in llvm libclc spirv-llvm-translator spirv-tools cmake; do
    brew list --versions "$formula" >/dev/null 2>&1 || missing+=("$formula")
done
if [ ${#missing[@]} -gt 0 ]; then
    echo "missing Homebrew packages: ${missing[*]}"
    echo "install them with: brew install ${missing[*]}"
    exit 1
fi
LLVM_BIN="$(brew --prefix llvm)/bin"
"$LLVM_BIN/llvm-config" --version

step "meson, ninja and Mesa's Python modules (venv, Python 3.10+)"
if [ ! -x "$VENV/bin/meson" ]; then
    PY="$(command -v python3.13 || command -v python3.12 || command -v python3.11 || command -v python3.10)"
    "$PY" -m venv "$VENV"
    "$VENV/bin/pip" install --quiet meson ninja mako pyyaml packaging
fi
export PATH="$VENV/bin:$LLVM_BIN:$PATH"

step "KosmicKrisp ($MESA_TAG)"
if [ ! -f "$KK/lib/libvulkan_kosmickrisp.dylib" ]; then
    [ -d "$SRC/mesa-kk" ] || git clone -q --depth 1 --branch "$MESA_TAG" \
        https://gitlab.freedesktop.org/mesa/mesa.git "$SRC/mesa-kk"
    git -C "$SRC/mesa-kk" rev-parse HEAD
    [ -d "$SRC/mesa-kk/build" ] || meson setup "$SRC/mesa-kk/build" "$SRC/mesa-kk" \
        --prefix "$KK" --libdir lib --buildtype=release -Dplatforms=macos \
        -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false -Dzstd=disabled --prefer-static
    ninja -C "$SRC/mesa-kk/build"
    meson install -C "$SRC/mesa-kk/build"
fi

step "Vulkan headers and loader ($VULKAN_TAG)"
if [ ! -f "$KK/lib/libvulkan.1.dylib" ]; then
    for repo in Vulkan-Headers Vulkan-Loader; do
        [ -d "$SRC/$repo" ] || git clone -q --depth 1 --branch "$VULKAN_TAG" \
            "https://github.com/KhronosGroup/$repo.git" "$SRC/$repo"
        cmake -S "$SRC/$repo" -B "$SRC/$repo/build" -G Ninja -DCMAKE_MAKE_PROGRAM="$VENV/bin/ninja" \
            -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$KK" -DCMAKE_PREFIX_PATH="$KK"
        cmake --build "$SRC/$repo/build"
        cmake --install "$SRC/$repo/build"
    done
fi

step "virglrenderer on the Vulkan loader"
if [ ! -f "$KK/lib/libvirglrenderer.dylib" ]; then
    [ -d "$SRC/virgl-krunkit/build-kk" ] || PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" meson setup \
        "$SRC/virgl-krunkit/build-kk" "$SRC/virgl-krunkit" \
        --prefix "$KK" --libdir lib --buildtype release \
        -Dvenus=true -Drender-server=false -Dplatforms= -Ddrm=disabled -Dvideo=false -Dtests=false \
        -Dvulkan-library=vulkan -Dc_args="-I$KK/include" \
        -Dc_link_args="-L$KK/lib -Wl,-rpath,$KK/lib -Wl,-rpath,$PREFIX/lib"
    meson compile -C "$SRC/virgl-krunkit/build-kk"
    meson install -C "$SRC/virgl-krunkit/build-kk"
fi

step "host probe (scripts/host/vk-probe.c) on KosmicKrisp"
ICD="$KK/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json"
clang -Wall -O1 -I"$KK/include" "$ROOT/scripts/host/vk-probe.c" -L"$KK/lib" -lvulkan \
    -Wl,-rpath,"$KK/lib" -o "$TP/vk-probe-kk"
VK_DRIVER_FILES="$ICD" "$TP/vk-probe-kk"
echo "done: $KK"
echo "HYPERVISOR_VIRGL_LIBRARY=$KK/lib/libvirglrenderer.dylib VK_DRIVER_FILES=$ICD"
