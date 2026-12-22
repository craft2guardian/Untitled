#!/bin/bash
# Builds the KosmicKrisp variant of the GPU stack (Documentation/GPU.md,
# stage 5) into build/third_party/prefix-kk, next to the MoltenVK one:
#
#   KosmicKrisp     Mesa's Vulkan driver for Metal (an ICD, Vulkan 1.4)
#   Vulkan loader   Khronos Vulkan-Loader and Vulkan-Headers, to load it
#   virglrenderer   upstream 1.3.0 with scripts/patches/virglrenderer-1.3.0-macos
#                   (the krunkit in-process Venus context ported to 1.3.0, plus
#                   our external-memory, Metal-heap import and foreign-queue
#                   emulation; the experimental/ folder is not applied),
#                   linked to the loader; it
#                   goes to build/third_party/prefix-kk13. 1.3.0 is needed
#                   because the krunkit fork's Venus protocol has no
#                   VK_KHR_maintenance5, which Zink requires.
#
# Run scripts/build-venus-deps.sh first: it builds libepoxy. Needs Homebrew's llvm, libclc, spirv-llvm-translator,
# spirv-tools and cmake (KosmicKrisp's own build requirements); this script
# checks for them and does not install anything outside build/third_party.
#
# Use: HYPERVISOR_VIRGL_LIBRARY=build/third_party/prefix-kk13/lib/libvirglrenderer.dylib
#      VK_DRIVER_FILES=build/third_party/prefix-kk/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json
#      MESA_KK_EXPERIMENTAL=custom_border   (Zink warns without custom border colours)
#
# HYPERVISOR_GPU_EXPERIMENTAL=1 builds the stack KWin on Zink needs (GPU.md,
# runs 20-26) into separate folders (prefix-kk-exp, prefix-kk13-exp and
# src/*-exp): KosmicKrisp with scripts/patches/mesa-26.3.2-kosmickrisp, and
# virglrenderer with experimental/ patches merged into the series by number.
# Run it with MESA_KK_EXPERIMENTAL=custom_border,linear_render_target.
set -euo pipefail

ROOT="${HYPERVISOR_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
TP="$ROOT/build/third_party"
SRC="$TP/src"
PREFIX="$TP/prefix"          # MoltenVK variant (libepoxy comes from here)
KK="$TP/prefix-kk"
KK13="$TP/prefix-kk13"       # virglrenderer 1.3.0 + series
EXP=""
if [ "${HYPERVISOR_GPU_EXPERIMENTAL:-0}" = 1 ]; then
    EXP="-exp"
    KK="$TP/prefix-kk$EXP"
    KK13="$TP/prefix-kk13$EXP"
fi
VENV="$TP/venv-kk"

MESA_TAG="mesa-26.3.2"
VULKAN_TAG="v1.4.372"
VIRGL_TAG="1.3.0"
SERIES="$ROOT/scripts/patches/virglrenderer-1.3.0-macos"

step() { printf '\n== %s\n' "$*"; }

step "requirements"
[ -f "$PREFIX/lib/pkgconfig/epoxy.pc" ] || {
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
    M="$SRC/mesa-kk$EXP"
    if [ ! -d "$M" ]; then
        git clone -q --depth 1 --branch "$MESA_TAG" https://gitlab.freedesktop.org/mesa/mesa.git "$M"
        if [ -n "$EXP" ]; then
            for d in "$ROOT"/scripts/patches/mesa-26.3.2-kosmickrisp/*.diff; do
                git -C "$M" apply "$d"
            done
        fi
    fi
    git -C "$M" rev-parse HEAD
    [ -d "$M/build" ] || meson setup "$M/build" "$M" \
        --prefix "$KK" --libdir lib --buildtype=release -Dplatforms=macos \
        -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false -Dzstd=disabled --prefer-static
    ninja -C "$M/build"
    meson install -C "$M/build"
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

step "virglrenderer $VIRGL_TAG with the macOS series, on the Vulkan loader"
V="$SRC/virgl-mac13$EXP"
if [ ! -d "$V" ]; then
    git clone -q --branch "$VIRGL_TAG" https://gitlab.freedesktop.org/virgl/virglrenderer.git "$V"
    git -C "$V" checkout -q -b mac13
    # by patch number, experimental/ ones included when asked for
    { ls "$SERIES"/*.patch; [ -z "$EXP" ] || ls "$SERIES"/experimental/*.patch; } |
        awk -F/ '{ print $NF "\t" $0 }' | sort | cut -f2- |
        while IFS= read -r p; do
            git -C "$V" -c user.name=build -c user.email=build@localhost am -q "$p"
        done
fi
git -C "$V" log --oneline -8
if [ ! -f "$KK13/lib/libvirglrenderer.dylib" ]; then
    [ -d "$V/build" ] || PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$KK/lib/pkgconfig" meson setup \
        "$V/build" "$V" --prefix "$KK13" --libdir lib --buildtype release \
        -Dvenus=true -Drender-server=false -Dplatforms= -Ddrm-renderers= -Dvideo=false \
        -Dtests=false -Dvulkan-dload=false -Dc_args="-I$KK/include" \
        -Dc_link_args="-L$KK/lib -Wl,-rpath,$KK/lib -Wl,-rpath,$PREFIX/lib"
    meson compile -C "$V/build"
    meson install -C "$V/build"
fi

step "host probe (scripts/host/vk-probe.c) on KosmicKrisp"
ICD="$KK/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json"
clang -Wall -O1 -I"$KK/include" "$ROOT/scripts/host/vk-probe.c" -L"$KK/lib" -lvulkan \
    -Wl,-rpath,"$KK/lib" -o "$TP/vk-probe-kk"
VK_DRIVER_FILES="$ICD" "$TP/vk-probe-kk"
echo "done: $KK13"
echo "HYPERVISOR_VIRGL_LIBRARY=$KK13/lib/libvirglrenderer.dylib VK_DRIVER_FILES=$ICD MESA_KK_EXPERIMENTAL=custom_border"
