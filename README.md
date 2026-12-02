# NVIDIA on Parrot/Debian hybrid laptops: driver + HDMI that actually works

Fixes: proprietary NVIDIA driver installed, `nvidia-smi` works, but the external display
(HDMI) is never detected.

Tested on: Parrot Security 7.4 (Debian 13 base), ASUS laptop, RTX 4060 Max-Q (AD107M) + AMD
Phoenix iGPU, driver 550.163.01 from the Parrot repo, kernel 6.12.113+deb13, KDE Plasma
(Wayland), Secure Boot off, LUKS root. Anything else is untested.

## Root cause

On this driver branch `nvidia-drm.modeset` defaults to `0`. The NVIDIA DRM device (`card1`)
still registers, so everything looks healthy (`nvidia-smi` fine, module loaded), but it
exposes **zero connectors**. On many hybrid laptops the HDMI port is wired to the dGPU, so
without modesetting the port does not exist as far as the system is concerned. The AMD card
only ever shows `eDP-1` plus DP connectors.

Symptom check:

```bash
sudo cat /sys/module/nvidia_drm/parameters/modeset   # N = this bug
for c in /sys/class/drm/card*-*; do echo "$c: $(cat $c/status)"; done   # no card1-HDMI-A-*
```

### Second issue: HDMI only works after a warm reboot

With the above fixed, HDMI still was not detected after a cold power-on, only after a
reboot. The kernel side is identical in both cases (same cmdline, `modeset=Y`, connectors
present); the difference is that X/KScreen sees `HDMI-1-0` as disconnected on a cold boot.
Cause: the driver enables Runtime D3 (`/proc/driver/nvidia/gpus/*/power` shows
`Runtime D3 status: Enabled (fine-grained)`). The dGPU powers off while idle and misses the
HDMI hotplug when the monitor wakes up later than the first probe. On a warm reboot the
monitor is already awake, so it is detected.

Fix: `nvidia.NVreg_DynamicPowerManagement=0x00` on the kernel cmdline keeps the dGPU powered.
Cost: a few watts more on battery. Skip with `--keep-rtd3` if you prefer battery life and can
live with replugging the cable. The cmdline form uses the module's internal name, so it works
despite Debian's renamed module files.

Note: Debian renames the module *files* (`nvidia-current-drm`), but the loaded module is
`nvidia_drm`. Use the internal name for sysfs paths.

## What the script does

`parrot-nvidia-fix.sh`, run as root:

1. Installs `nvidia-driver`, `firmware-misc-nonfree`, `nvidia-smi`, and headers for the
   running kernel (skip with `--skip-install`).
2. Writes `/etc/modprobe.d/blacklist-nouveau.conf` if missing.
3. Backs up `/etc/default/grub` (timestamped), then appends to
   `GRUB_CMDLINE_LINUX_DEFAULT`: `modprobe.blacklist=nouveau`, `nvidia-drm.modeset=1` and
   `nvidia.NVreg_DynamicPowerManagement=0x00` (the latter skipped with `--keep-rtd3`).
   Handles single or double quotes, never duplicates, never touches other parameters
   (LUKS `cryptdevice=`/`root=` stay intact). Aborts without writing if the result looks wrong.
4. `update-initramfs -u -k all`, `update-grub`.
5. Does **not** reboot. You do.

All changes live in `/etc/default/grub`, `/etc/modprobe.d` and the initramfs, so this is a
**one-time run per machine**. Running it again is safe (nothing is duplicated) but not needed.

```bash
sudo ./parrot-nvidia-fix.sh              # full run
sudo ./parrot-nvidia-fix.sh --skip-install   # driver already installed, just fix boot params
sudo ./parrot-nvidia-fix.sh --keep-rtd3  # don't disable dGPU power management
sudo ./parrot-nvidia-fix.sh --check      # read-only state report
```

After reboot, `--check` should show: nouveau not loaded, nvidia loaded, `modeset: Y`,
`rtd3: Disabled`, and an
`HDMI-A-*` connector under the `nvidia` driver. Plug the cable in first, connector status is only live with a cable.

## Rollback

```bash
sudo cp -a /etc/default/grub.bak.<timestamp> /etc/default/grub
sudo update-grub && sudo reboot
```

Black screen at boot after the change: at GRUB press `e`, delete `nvidia-drm.modeset=1`
from the `linux` line, Ctrl+X to boot, then roll back as above.

## Kernel choice (read this)

Debian's 550 branch is built for Debian 13's 6.12 kernel. On Parrot 7.4 the default kernel
is 7.1.x. DKMS built the module fine on both 6.12.113 and 7.1.13 here, but only 6.12 was
actually run and verified. Treat 7.1 as unverified.

To make 6.12 the default boot entry (titles must match `grep -E "^\s*(menuentry|submenu) "
/boot/grub/grub.cfg | cut -d"'" -f2` exactly):

```bash
sudo apt install linux-image-6.12.113+deb13-amd64 linux-headers-6.12.113+deb13-amd64
sudo sed -i 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT="Advanced options for Parrot OS 7 GNU/Linux>Parrot OS 7 GNU/Linux, with Linux 6.12.113+deb13-amd64"|' /etc/default/grub
sudo update-grub
```

Pinned by version: if that exact kernel gets replaced by a newer 6.12 later, update the line.

## Secure Boot

If enabled, DKMS signs modules with its own MOK key and you must enroll it
(`mokutil`, set a password, confirm in the blue MokManager screen on next boot), otherwise the
module silently refuses to load. The script warns if it detects Secure Boot.

## Using the NVIDIA GPU

Display is driven through the AMD iGPU / NVIDIA outputs as the compositor decides. For
rendering workloads on the dGPU (PRIME render offload):

```bash
__NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia <command>
__NV_PRIME_RENDER_OFFLOAD=1 __VK_LAYER_NV_optimus=NVIDIA_only <vulkan command>
```

Steam is 32-bit and needs the i386 driver libs, otherwise games cannot see the card:

```bash
sudo dpkg --add-architecture i386 && sudo apt update
sudo apt install nvidia-driver-libs:i386
```

Steam per-game launch option: `__NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only %command%`

Compute (CUDA, hashcat) needs no offload variables. For hashcat install `nvidia-opencl-icd`
and check `hashcat -I` lists the GPU and not only a CPU/pocl device.

## Troubleshooting

| Symptom | Likely cause / next step |
|---|---|
| `nvidia-smi` cannot communicate with the driver | nouveau still loaded (`lsmod`), Secure Boot blocking the module, or DKMS not built for the booted kernel (`dkms status`). `dmesg \| grep -iE 'nvidia\|nvrm'` |
| nouveau still loads after the fix | stale initramfs for the booted kernel: `sudo update-initramfs -u -k $(uname -r)`; confirm `modprobe.blacklist=nouveau` in `/proc/cmdline` |
| HDMI only works after a reboot / replug | Runtime D3, see "Second issue" above; `--check` should say `rtd3: Disabled` |
| `modeset` still `N` after reboot | parameter not on the cmdline (`cat /proc/cmdline`); check the grub line and that `update-grub` ran |
| Connector exists but KDE ignores it / flicker | Wayland on the old 550 branch is rough (no explicit sync); try the Plasma (X11) session |
| No HDMI connector even with modeset `Y` and cable in | port may be routed elsewhere (MUX / BIOS GPU mode, or USB-C DP alt mode lives on the AMD side); not covered here |

## Reminder: `/sys/module/nvidia_drm/parameters/modeset` is root-readable only

"Permission denied" as a normal user is not an error, use sudo.
