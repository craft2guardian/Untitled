# Troubleshooting

## Signing and entitlements

**"Virtualization.framework is unavailable: VZVirtualMachine.isSupported is false"**

* The binary is not signed with `com.apple.security.virtualization`. Build with `scripts/build.sh`. Check with:
  ```bash
  codesign -d --entitlements - build/hvctl
  ```
* The process runs under Rosetta (`hvctl info` shows "(Rosetta …)"). Build for arm64.
* macOS itself is a VM without nested virtualisation (e.g. CI runners). Use real hardware.

**"code object is not signed at all" / the app won't launch after copying.** Run
`scripts/build.sh` again. Ad-hoc signatures are tied to the exact binary.

## Boot problems

**Kernel boot fails immediately with a vague error.** `VZLinuxBootLoader`
needs an uncompressed ARM64 `Image`. Run `hvctl inspect <kernel>`. For `gzip`
or `efiZBootKernel(gzip)`, run `hvctl extract-kernel <in> <out>`. For other
zboot compressions, boot through EFI.

**No serial output.** Linux writes to the VirtIO console only with
`console=hvc0` on the kernel command line. The Fedora installer's EFI boot
menu does not add it, so use the Display tab. For an installed system, add
`console=hvc0` with `grubby --update-kernel=ALL --args=console=hvc0`.

**Black display after "Start".** Click into the display to focus it. If it
stays black, check the Console tab and `console.log` in the VM bundle. Make
sure the media is AArch64 (`hvctl inspect`).

**After installing, the installer boots again.** Detach the media (Settings ›
Installation media › Attach at boot, or `hvctl detach-media <name>`).

**The VM boots to the UEFI shell instead of Fedora.** The NVRAM
(`efi-vars.fd`) lacks a boot entry. Inside the shell, run
`FS0:\EFI\fedora\shimaa64.efi`, then in Fedora run `sudo efibootmgr` to check
the entries. Do not delete `efi-vars.fd` without a backup.

## Fedora raw images

Some Fedora AArch64 editions ship as `*.raw.xz` disk images rather than
installer ISOs. Decompress with `xz -dk image.raw.xz`. `hvctl inspect` should
then report `rawGPTDisk`. Two options:

* Attach it as installation media (it boots as a USB disk), or
* Use it as the VM's disk: create a VM, stop it, and replace `disk-0.img` with
  a copy of the raw image (`cp -c` makes an APFS clone). Then grow it with
  Settings › Disk capacity and resize the guest's root partition.
  HYPERVISOR never replaces a disk image itself.

## Storage

* **Disk full on the host:** sparse images grow as the guest writes and do not
  shrink when it deletes. Run `sudo fstrim -av` in the guest. Whether VZ passes
  TRIM through to free host blocks is not yet verified.
* **Shrinking a disk** is refused by design. Create a new VM and copy the data.
* **Guest file-system errors after a host crash:** use `synchronizationMode` `full`
  for the most durable writes (slower).

## Networking

* NAT uses the macOS shared-network DHCP. The guest typically gets an address in `192.168.64.0/24`.
* No network: in the guest, check `ip addr` and `nmcli`. On the host, VPN or firewall software can block the shared network.
* "Network disconnected" in the UI comes from VZ's delegate callback. Restart the VM.

## Display

* No 3D acceleration is available (see BACKENDS.md). If Plasma is sluggish, lower the resolution in Settings and disable desktop effects.
* Window resizing changes the guest resolution only when "Resize guest display with the window" is on and the guest's virtio-gpu driver supports it.

## Verifying Fedora downloads

```bash
curl -O https://fedoraproject.org/fedora.gpg
```
```bash
gpgv --keyring ./fedora.gpg Fedora-*-CHECKSUM
```
```bash
shasum -a 256 -c Fedora-*-CHECKSUM --ignore-missing
```

The app's wizard checks the SHA-256 you paste. The GPG step above verifies
that the CHECKSUM file itself is authentic.
