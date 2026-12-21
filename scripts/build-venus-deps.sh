#!/bin/bash
# Builds the GPU stage 4 dependencies (Documentation/GPU.md) into
# build/third_party/prefix, without touching Homebrew or system folders:
#
#   meson + ninja   in a Python venv (build/third_party/venv)
#   MoltenVK        the official KhronosGroup release (Vulkan on Metal)
#   libepoxy        virglrenderer requires it even when only Venus is used
#   virglrenderer   the krunkit fork, which adds the macOS memory path
#                   (host-visible Vulkan memory exported as a mapped pointer),
#                   with scripts/patches/virglrenderer-*.patch applied
#
# Re-running is safe: finished steps are skipped. Delete build/third_party to
# start over. Needs network access to github.com and gitlab.freedesktop.org.
set -euo pipefail

ROOT="${HYPERVISOR_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
TP="$ROOT/build/third_party"
SRC="$TP/src"
PREFIX="$TP/prefix"
VENV="$TP/venv"

MOLTENVK_VERSION="v1.4.2"
EPOXY_VERSION="1.5.10"
VIRGL_REPO="https://gitlab.freedesktop.org/slp/virglrenderer.git"
VIRGL_TAG="0.10.4e-krunkit"

mkdir -p "$SRC" "$PREFIX/lib" "$PREFIX/include"

step() { printf '\n== %s\n' "$*"; }

step "meson and ninja (venv)"
if [ ! -x "$VENV/bin/meson" ]; then
    # meson 1.12+ needs Python 3.10+; Xcode's python3 is 3.9.
    PY="$(command -v python3.13 || command -v python3.12 || command -v python3)"
    "$PY" -m venv "$VENV"
    "$VENV/bin/pip" install --quiet --upgrade pip
    "$VENV/bin/pip" install --quiet meson ninja
fi
export PATH="$VENV/bin:$PATH"
meson --version; ninja --version

step "MoltenVK $MOLTENVK_VERSION"
if [ ! -f "$PREFIX/lib/libMoltenVK.dylib" ]; then
    archive="$SRC/MoltenVK-macos-$MOLTENVK_VERSION.tar"
    [ -f "$archive" ] || curl -fL --retry 3 -o "$archive" \
        "https://github.com/KhronosGroup/MoltenVK/releases/download/$MOLTENVK_VERSION/MoltenVK-macos.tar"
    shasum -a 256 "$archive"
    rm -rf "$SRC/MoltenVK-release"; mkdir -p "$SRC/MoltenVK-release"
    tar -xf "$archive" -C "$SRC/MoltenVK-release"
    mvk="$SRC/MoltenVK-release/MoltenVK/MoltenVK"   # holds include/ and dylib/
    dylib="$(find "$mvk" -name libMoltenVK.dylib -path '*macOS*' | head -1)"
    [ -n "$dylib" ] || dylib="$(find "$mvk" -name libMoltenVK.dylib | head -1)"
    cp "$dylib" "$PREFIX/lib/"
    install_name_tool -id "@rpath/libMoltenVK.dylib" "$PREFIX/lib/libMoltenVK.dylib" 2>/dev/null
    codesign --force --sign - "$PREFIX/lib/libMoltenVK.dylib"   # install_name_tool voids the signature
    cp -R "$mvk/include/"* "$PREFIX/include/"
fi
ls "$PREFIX/include"

step "libepoxy $EPOXY_VERSION"
if [ ! -f "$PREFIX/lib/pkgconfig/epoxy.pc" ]; then
    [ -d "$SRC/libepoxy" ] || git clone -q --depth 1 --branch "$EPOXY_VERSION" \
        https://github.com/anholt/libepoxy.git "$SRC/libepoxy"
    meson setup "$SRC/libepoxy/build" "$SRC/libepoxy" --prefix "$PREFIX" --libdir lib \
        -Degl=no -Dglx=no -Dx11=false -Dtests=false --buildtype release
    meson install -C "$SRC/libepoxy/build"
fi

step "virglrenderer $VIRGL_TAG (Venus only)"
[ -d "$SRC/virgl-krunkit" ] || git clone -q --depth 1 --branch "$VIRGL_TAG" "$VIRGL_REPO" "$SRC/virgl-krunkit"
git -C "$SRC/virgl-krunkit" rev-parse HEAD
# Our patches (scripts/patches), applied once each; a newly applied one forces a rebuild.
patched=0
for patch in "$ROOT"/scripts/patches/virglrenderer-*.patch; do
    if git -C "$SRC/virgl-krunkit" apply --reverse --check "$patch" 2>/dev/null; then
        echo "already applied: $(basename "$patch")"
    else
        git -C "$SRC/virgl-krunkit" apply "$patch"
        echo "applied: $(basename "$patch")"
        patched=1
    fi
done
if [ ! -f "$PREFIX/lib/libvirglrenderer.dylib" ] || [ $patched = 1 ]; then
    [ -d "$SRC/virgl-krunkit/build" ] || PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" meson setup \
        "$SRC/virgl-krunkit/build" "$SRC/virgl-krunkit" \
        --prefix "$PREFIX" --libdir lib --buildtype release \
        -Dvenus=true -Drender-server=false -Dplatforms= -Ddrm=disabled -Dvideo=false -Dtests=false \
        -Dc_args="-I$PREFIX/include" -Dc_link_args="-L$PREFIX/lib -Wl,-rpath,$PREFIX/lib"
    meson compile -C "$SRC/virgl-krunkit/build"
    meson install -C "$SRC/virgl-krunkit/build"
fi
ls -la "$PREFIX/lib"

step "host probes (scripts/host)"
for probe in vk-probe venus-probe; do
    lib=$([ $probe = vk-probe ] && echo MoltenVK || echo virglrenderer)
    clang -Wall -O1 -I"$PREFIX/include" "$ROOT/scripts/host/$probe.c" -L"$PREFIX/lib" -l$lib \
        -Wl,-rpath,"$PREFIX/lib" -o "$TP/$probe"
    "$TP/$probe"
done
echo "done: $PREFIX"
