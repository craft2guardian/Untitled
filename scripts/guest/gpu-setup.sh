#!/bin/bash
# Sets up a Fedora KDE guest to render on HYPERVISOR's experimental 3D GPU
# (Documentation/GPU.md). Run it inside the VM, with the GPU turned on in the
# VM's settings:
#
#   sudo mount -t virtiofs hypervisor-gpu /mnt
#   sudo bash /mnt/gpu-setup.sh install    then restart the VM
#   sudo bash /mnt/gpu-setup.sh status
#   sudo bash /mnt/gpu-setup.sh remove     undoes install (Mesa stays updated)
#
# What install does:
# - updates Mesa to 26.3.2 or later, the oldest version tested;
# - adds a service that looks for the GPU at each boot. Only when it is there
#   does it remove /dev/udmabuf (KWin would pick a software renderer through
#   it) and record the render node;
# - adds a generator that then points the user's session at the GPU.
# With the GPU turned off, the desktop renders in software, as before.
set -u
MESA_MIN=26.3.2
HELPER=/usr/local/libexec/hypervisor-gpu-detect
SERVICE=/etc/systemd/system/hypervisor-gpu.service
GENERATOR=/etc/systemd/user-environment-generators/90-hypervisor-gpu
STATE=/run/hypervisor-gpu
ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json

fail() { echo "error: $*" >&2; exit 1; }

write_helper() {
    mkdir -p "$(dirname "$HELPER")"
    cat >"$HELPER" <<'HELPER_END'
#!/bin/bash
# HYPERVISOR 3D GPU: prints the render node of a virtio-gpu that has no
# outputs and has negotiated CONTEXT_INIT (bit 4). With "apply", also gets the
# session ready to use it. Installed by gpu-setup.sh.
find_node() {
    local node device virtio features
    for node in /sys/class/drm/renderD*; do
        # The PCI device; its virtio device, with the feature bits, is below it.
        device=$(readlink -f "$node/device") || continue
        for virtio in "$device"/virtio*; do
            [ "$(cat "$virtio/device" 2>/dev/null)" = 0x0010 ] || continue
            features=$(cat "$virtio/features")
            [ "${features:4:1}" = 1 ] || continue
            ls -d "$device"/drm/card*/card*-* >/dev/null 2>&1 && continue
            echo "/dev/dri/$(basename "$node")"
            return 0
        done
    done
    return 1
}
if [ "${1:-}" != apply ]; then find_node; exit; fi
rm -rf /run/hypervisor-gpu
for i in $(seq 20); do
    node=$(find_node) && break
    # Wait only while a GPU has no driver yet.
    waiting=0
    for d in /sys/bus/virtio/devices/*; do
        [ "$(cat "$d/device")" = 0x0010 ] && [ ! -e "$d/driver" ] && waiting=1
    done
    [ $waiting = 1 ] || break
    sleep 0.25
done
if [ -z "$node" ]; then echo "no 3D GPU; the desktop renders in software"; exit 0; fi
rm -f /dev/udmabuf
mkdir -p /run/hypervisor-gpu
echo "$node" >/run/hypervisor-gpu/render-node
echo "3D GPU at $node"
HELPER_END
    chmod 755 "$HELPER"
}

write_service() {
    cat >"$SERVICE" <<SERVICE_END
[Unit]
Description=Find HYPERVISOR's experimental 3D GPU
After=systemd-udev-trigger.service local-fs.target
Before=display-manager.service systemd-user-sessions.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$HELPER apply

[Install]
WantedBy=multi-user.target
SERVICE_END
}

write_generator() {
    mkdir -p "$(dirname "$GENERATOR")"
    cat >"$GENERATOR" <<GENERATOR_END
#!/bin/sh
# Points a user's session at HYPERVISOR's 3D GPU, when this boot has one.
[ "\$(id -u)" -ge 1000 ] && [ -r $STATE/render-node ] || exit 0
read -r node <$STATE/render-node
echo "KWIN_RENDER_NODES=\$node"
echo "MESA_LOADER_DRIVER_OVERRIDE=zink"
echo "VK_DRIVER_FILES=$ICD"
GENERATOR_END
    chmod 755 "$GENERATOR"
}

mesa_version() { rpm -q --qf '%{VERSION}\n' mesa-dri-drivers 2>/dev/null | head -1; }
new_enough() { [ -n "$1" ] && [ "$(printf '%s\n' "$MESA_MIN" "$1" | sort -V | head -1)" = "$MESA_MIN" ]; }

install_all() {
    [ "$(id -u)" = 0 ] || fail "run this with sudo"
    [ "$(uname -m)" = aarch64 ] || fail "this is not an ARM64 guest"
    command -v dnf >/dev/null || fail "only Fedora is supported"
    write_helper
    node=$("$HELPER") || { rm -f "$HELPER"; fail "no 3D GPU found. Turn it on in the VM's settings in HYPERVISOR, start the VM and run this again. Nothing was changed."; }
    echo "3D GPU at $node"
    if ! new_enough "$(mesa_version)"; then
        echo "Updating Mesa (now $(mesa_version), needs $MESA_MIN) ..."
        dnf -y --setopt=install_weak_deps=False upgrade 'mesa-*' || { rm -f "$HELPER"; fail "the Mesa update failed; nothing else was changed"; }
    fi
    new_enough "$(mesa_version)" || { rm -f "$HELPER"; fail "Fedora offers Mesa $(mesa_version); $MESA_MIN or later is needed"; }
    [ -f "$ICD" ] || dnf -y install mesa-vulkan-drivers
    [ -f "$ICD" ] || { rm -f "$HELPER"; fail "$ICD is missing"; }
    write_service
    write_generator
    command -v restorecon >/dev/null && restorecon "$HELPER" "$SERVICE" "$GENERATOR"
    systemctl daemon-reload
    systemctl enable hypervisor-gpu.service || fail "could not enable the service"
    echo "Done. Restart the VM to use the 3D GPU."
    echo "If the desktop does not come up, turn the GPU off in the VM's settings: it then renders in software."
}

remove_all() {
    [ "$(id -u)" = 0 ] || fail "run this with sudo"
    systemctl disable hypervisor-gpu.service 2>/dev/null
    rm -f "$HELPER" "$SERVICE" "$GENERATOR"
    systemctl daemon-reload
    echo "Removed. Restart the VM to go back to software rendering."
}

status() {
    echo "Mesa: $(mesa_version)"
    [ -f "$GENERATOR" ] && echo "Setup: installed" || echo "Setup: not installed"
    if [ -r "$STATE/render-node" ]; then echo "This boot: 3D GPU at $(cat "$STATE/render-node")"
    else echo "This boot: the 3D GPU is not in use"; fi
}

case "${1:-}" in
install) install_all ;;
remove) remove_all ;;
status) status ;;
*) echo "usage: sudo bash gpu-setup.sh install|remove|status"; exit 64 ;;
esac
