#!/usr/bin/env bash
# parrot-nvidia-fix.sh
# NVIDIA proprietary driver + working external display (HDMI) on Parrot/Debian hybrid laptops.
# Root cause it fixes: nvidia-drm.modeset defaults to 0 on the 550 branch, so the NVIDIA DRM
# card registers but exposes no connectors -> HDMI wired to the dGPU never shows up.
# Second fix: with Runtime D3 the dGPU sleeps and misses the HDMI hotplug on a cold boot, so the
# monitor only showed up after a warm reboot. Disabled via nvidia.NVreg_DynamicPowerManagement=0x00.
# Everything is written to the GRUB cmdline / initramfs: run once, it persists across boots.
#
# Usage:  sudo ./parrot-nvidia-fix.sh [--check] [--skip-install] [--keep-rtd3] [-h]
set -euo pipefail

GRUB_FILE="${GRUB_FILE:-/etc/default/grub}"
BLACKLIST_FILE="${BLACKLIST_FILE:-/etc/modprobe.d/blacklist-nouveau.conf}"
MODE=apply
SKIP_INSTALL=0
KEEP_RTD3=0

log()  { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
sudo ./parrot-nvidia-fix.sh [options]
  --check         only report state (driver, modeset, cmdline, DRM connectors), change nothing
  --skip-install  skip apt install (driver already installed), only fix boot params/initramfs
  --keep-rtd3     keep dGPU runtime power management (better battery, but HDMI may only be
                  detected after a warm reboot / replug)
  -h, --help      this text
EOF
}

mod_loaded() { [ -d "/sys/module/$1" ]; }

check() {
  local c base card drv
  echo "kernel:      $(uname -r)"
  echo "session:     ${XDG_SESSION_TYPE:-unknown}"
  echo "nouveau:     $(mod_loaded nouveau && echo LOADED || echo not loaded)"
  echo "nvidia:      $(mod_loaded nvidia && echo loaded || echo NOT loaded)"
  echo "modeset:     $(cat /sys/module/nvidia_drm/parameters/modeset 2>/dev/null || echo 'n/a (nvidia_drm not loaded)')"
  echo "cmdline:     $(grep -oE 'modprobe\.blacklist=[^ ]*|nvidia-drm\.modeset=[^ ]*|nvidia\.NVreg_DynamicPowerManagement=[^ ]*' /proc/cmdline | tr '\n' ' ')"
  echo "rtd3:        $(sed -n 's/^Runtime D3 status: *//p' /proc/driver/nvidia/gpus/*/power 2>/dev/null | head -n1 || true)"
  if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi -L || warn "nvidia-smi cannot talk to the driver"
  else
    warn "nvidia-smi not installed"
  fi
  echo "connectors:"
  for c in /sys/class/drm/card*-*; do
    [ -e "$c/status" ] || continue
    base=$(basename "$c"); card=${base%%-*}
    drv=$(sed -n 's/^DRIVER=//p' "/sys/class/drm/$card/device/uevent" 2>/dev/null || true)
    printf '  %-22s %-13s (%s)\n' "$base" "$(cat "$c/status")" "${drv:-?}"
  done
}

# add_cmdline_param key=value  -> appends to GRUB_CMDLINE_LINUX_DEFAULT (single or double quoted)
add_cmdline_param() {
  local param="$1" key line tmp
  key="${param%%=*}"
  line=$(grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB_FILE" || true)
  [ -n "$line" ] || die "no GRUB_CMDLINE_LINUX_DEFAULT line in $GRUB_FILE"

  if printf '%s' "$line" | grep -qE "[ '\"]${param//./\\.}([ '\"]|$)"; then
    log "already set: $param"
    return 0
  fi
  if printf '%s' "$line" | grep -qE "[ '\"]${key//./\\.}="; then
    case "$key" in
      nvidia*)
        sed -i -E "/^GRUB_CMDLINE_LINUX_DEFAULT=/s/${key//./\\.}=[^ '\"]*/$param/" "$GRUB_FILE"
        log "changed: $param"
        return 0 ;;
    esac
    warn "$key already present with another value, not touching it"
    return 0
  fi

  tmp=$(mktemp)
  awk -v p="$param" '
    /^GRUB_CMDLINE_LINUX_DEFAULT=/ && !done {
      q = substr($0, index($0, "=") + 1, 1)
      sub(q "[[:space:]]*$", "")
      print $0 " " p q
      done = 1; next
    }
    { print }' "$GRUB_FILE" > "$tmp"

  grep -qF "$param" "$tmp" || { rm -f "$tmp"; die "failed to add $param, grub file untouched"; }
  [ "$(wc -l < "$tmp")" -eq "$(wc -l < "$GRUB_FILE")" ] || { rm -f "$tmp"; die "line count changed, grub file untouched"; }
  cat "$tmp" > "$GRUB_FILE"
  rm -f "$tmp"
  log "added: $param"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) MODE=check ;;
      --skip-install) SKIP_INSTALL=1 ;;
      --keep-rtd3) KEEP_RTD3=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage; die "unknown option: $1" ;;
    esac
    shift
  done

  [ "$(id -u)" -eq 0 ] || die "run as root: sudo $0"
  if [ "$MODE" = check ]; then check; exit 0; fi
  command -v apt-get >/dev/null 2>&1 || die "apt-get not found (Debian/Parrot only)"
  [ -f "$GRUB_FILE" ] || die "$GRUB_FILE not found"

  if [ -d /sys/firmware/efi ] && command -v mokutil >/dev/null 2>&1 \
     && mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
    warn "Secure Boot is ENABLED: DKMS modules must be signed and the MOK enrolled at next boot, or the driver will not load."
  fi

  case "$(uname -r)" in
    [7-9].*|[1-9][0-9].*)
      warn "running kernel $(uname -r) is much newer than what the 550 branch ships with (Debian 13 uses 6.12). The DKMS build may work, runtime stability on this kernel is untested by this script. Consider booting a 6.12 kernel (see README)." ;;
  esac

  if [ "$SKIP_INSTALL" -eq 0 ]; then
    log "installing driver packages"
    apt-get update
    pkgs=(nvidia-driver firmware-misc-nonfree nvidia-smi)
    hdr="linux-headers-$(uname -r)"
    if apt-cache show "$hdr" >/dev/null 2>&1; then
      pkgs+=("$hdr")
    else
      warn "no package $hdr found; DKMS needs headers for every kernel you boot"
    fi
    apt-get install -y "${pkgs[@]}"
  fi

  if [ ! -f "$BLACKLIST_FILE" ]; then
    log "writing $BLACKLIST_FILE"
    printf 'blacklist nouveau\noptions nouveau modeset=0\n' > "$BLACKLIST_FILE"
  else
    log "$BLACKLIST_FILE exists, leaving it"
  fi

  backup="$GRUB_FILE.bak.$(date +%Y%m%d-%H%M%S)"
  cp -a "$GRUB_FILE" "$backup"
  log "grub backup: $backup"

  add_cmdline_param "modprobe.blacklist=nouveau"
  add_cmdline_param "nvidia-drm.modeset=1"
  if [ "$KEEP_RTD3" -eq 0 ]; then
    add_cmdline_param "nvidia.NVreg_DynamicPowerManagement=0x00"
  else
    log "--keep-rtd3: leaving dGPU runtime power management alone"
  fi

  log "regenerating initramfs for all kernels"
  update-initramfs -u -k all
  command -v update-grub >/dev/null 2>&1 || die "update-grub not found"
  log "updating grub"
  update-grub

  echo
  log "done. Reboot, then verify with:  sudo $0 --check"
  log "expected: nouveau not loaded, modeset 1, rtd3 Disabled, an HDMI-A-* connector under the nvidia card"
  log "rollback: sudo cp -a $backup $GRUB_FILE && sudo update-grub"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
