#!/usr/bin/env bash
#
# uninstall.sh — remove what ./install.sh (and the helpers it installs) put on
# the system. For package installs (AUR / .deb) use the package manager.
#
# Usage: ./uninstall.sh [--dry-run] [--yes]
#
# A ryzen_smu DKMS module is removed only if its dkms.conf names RamSleuth; any
# other ryzen_smu installation is left alone.
#
# Not removed: distro packages the installer may have added (dkms, zstd, acl,
# build tools) and files in your home directory (exports, snapshots, settings).

set -uo pipefail

DRY_RUN=0
ASSUME_YES=0
FAILED=0
KEEP_KEYS=0
FOREIGN_SMU=0
STATE_LIB="/var/lib/ramsleuth"

log()  { printf '[uninstall] %s\n' "$*"; }
warn() { printf '[uninstall] WARNING: %s\n' "$*" >&2; }
die()  { printf '[uninstall] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: ./uninstall.sh [--dry-run] [--yes]

  --dry-run   print what would be done, change nothing
              (run with sudo to include root-only files such as signing keys)
  --yes       do not ask for confirmation
  -h, --help  show this help
EOF
}

# Run one command; report a failure and carry on with the rest.
run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '  would run: %s\n' "$*"
  elif ! "$@"; then
    warn "failed: $*"
    FAILED=1
  fi
}

# Remove the paths that exist (files, links or directories).
remove() {
  local p
  for p in "$@"; do
    [[ -e "$p" || -L "$p" ]] && run rm -rf -- "$p"
  done
  return 0
}

refuse_package_install() {
  local bin="/usr/bin/ramsleuth-daemon"
  [[ -e "$bin" ]] || return 0
  if command -v pacman >/dev/null 2>&1 && pacman -Qo "$bin" >/dev/null 2>&1; then
    die "RamSleuth was installed as a pacman package — remove it with: sudo pacman -Rns \$(pacman -Qqo $bin)"
  fi
  if command -v dpkg >/dev/null 2>&1 && dpkg -S "$bin" >/dev/null 2>&1; then
    die "RamSleuth was installed as a .deb package — remove it with: sudo apt-get remove ramsleuth"
  fi
}

# Registered DKMS versions of module $1 (from `dkms status`).
dkms_versions() {
  command -v dkms >/dev/null 2>&1 || return 0
  dkms status 2>/dev/null | sed -nE "s|^$1[/,] ?([^,: ]+).*|\1|p" | sort -u
}

# All versions of module $1: registered ones plus staged-only source trees.
module_versions() {
  local d
  {
    dkms_versions "$1"
    for d in /usr/src/"$1"-*; do
      [[ -d "$d" ]] && printf '%s\n' "${d#/usr/src/"$1"-}"
    done
  } | sort -u
}

remove_module_version() {
  local module="$1" version="$2"
  if dkms_versions "$module" | grep -qxF -- "$version"; then
    run dkms remove "$module/$version" --all
  fi
  remove "/usr/src/$module-$version"
}

unload_module() {
  if grep -q "^$1 " /proc/modules 2>/dev/null; then
    run modprobe -r "$1"
  fi
}

remove_modules() {
  local v ours=()

  # ramsleuth_intel is RamSleuth's own module: every version goes.
  unload_module ramsleuth_intel
  for v in $(module_versions ramsleuth_intel); do
    remove_module_version ramsleuth_intel "$v"
  done
  remove /etc/modules-load.d/ramsleuth_intel.conf /usr/lib/depmod.d/ramsleuth_intel.conf

  # ryzen_smu is also shipped by others: only remove what RamSleuth staged.
  for v in $(module_versions ryzen_smu); do
    if grep -qs "RamSleuth" "/usr/src/ryzen_smu-$v/dkms.conf"; then
      ours+=("$v")
    else
      FOREIGN_SMU=1
      warn "keeping ryzen_smu/$v — not recognised as installed by RamSleuth (check with: dkms status)"
    fi
  done
  if [[ "$FOREIGN_SMU" -eq 0 ]]; then
    unload_module ryzen_smu
  elif [[ "${#ours[@]}" -gt 0 ]]; then
    warn "another ryzen_smu is installed — not unloading it; reboot to drop RamSleuth's copy from memory"
  fi
  for v in "${ours[@]}"; do
    remove_module_version ryzen_smu "$v"
  done
  if [[ "$FOREIGN_SMU" -eq 0 ]]; then
    remove /etc/modules-load.d/ryzen_smu.conf /usr/lib/depmod.d/ryzen_smu.conf
  fi
  remove /opt/ryzen-smu-src
}

# Ask the firmware to drop the Secure Boot keys the DKMS helpers enrolled. The
# enrollment can only be undone while the certificate still exists, so the keys
# are kept whenever that request does not succeed.
remove_signing_keys() {
  local cert der state
  for cert in "$STATE_LIB"/*-signing/cert.pem; do
    [[ -f "$cert" ]] || continue
    if ! command -v mokutil >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
      warn "mokutil/openssl missing — cannot check the enrollment of $cert"
      KEEP_KEYS=1
      continue
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '  would check the MOK enrollment of %s and request its deletion\n' "$cert"
      continue
    fi
    # mokutil reads DER only; the helpers write PEM.
    der="$(mktemp)" || { KEEP_KEYS=1; continue; }
    if ! openssl x509 -in "$cert" -outform DER -out "$der"; then
      warn "cannot convert $cert"
      KEEP_KEYS=1
    else
      state="$(mokutil --test-key "$der" 2>&1)"
      case "$state" in
        *"is not enrolled"*) ;;
        *"already enrolled"*)
          log "requesting removal of the enrolled key — choose a one-time password, then reboot and confirm"
          if mokutil --delete "$der"; then
            log "removal requested: reboot and confirm it in the blue MOK screen"
          else
            warn "mokutil --delete failed for $cert"
            KEEP_KEYS=1
          fi
          ;;
        *)
          warn "unclear enrollment state for $cert: $state"
          warn "if an import is still pending, do not confirm it at the next boot"
          KEEP_KEYS=1
          ;;
      esac
    fi
    rm -f -- "$der"
  done
}

remove_files() {
  local b icon
  for b in ramsleuth ramsleuth-daemon ramsleuth-client ramsleuth-tui \
           ramsleuth-bench ramsleuth-telemetry ramsleuth-setup \
           ramsleuth-install-ryzen-smu-dkms ramsleuth-install-intel-dkms; do
    remove "/usr/bin/$b"
  done
  remove /usr/lib/systemd/system/ramsleuth.service \
         /usr/lib/systemd/system-preset/ramsleuth.preset \
         /usr/share/polkit-1/actions/90-ramsleuth-setup.policy \
         /usr/share/applications/RamSleuth.desktop \
         /usr/share/pixmaps/ramsleuth.png \
         /usr/share/pixmaps/RamSleuth.png \
         /usr/share/ramsleuth \
         /usr/share/ryzen-smu-dkms \
         /usr/share/ramsleuth-intel-dkms \
         /usr/share/licenses/ramsleuth
  for icon in /usr/share/icons/hicolor/*/apps/ramsleuth.png \
              /usr/share/icons/hicolor/*/apps/RamSleuth.png; do
    remove "$icon"
  done
  remove /etc/dkms/framework.conf.d/ramsleuth-ryzen_smu.conf \
         /etc/dkms/framework.conf.d/ramsleuth-ramsleuth_intel.conf \
         /etc/ramsleuth \
         /run/ramsleuth
  if [[ "$KEEP_KEYS" -eq 1 ]]; then
    remove "$STATE_LIB"/*.log
    warn "keeping the signing keys in $STATE_LIB — resolve the MOK enrollment, then run this script again"
  else
    remove "$STATE_LIB"
  fi
}

# Print whatever is still there after the removal, one item per line. RamSleuth
# is searched by name, so files missing from the lists above show up too. What
# is kept on purpose (signing keys, a foreign ryzen_smu) is not reported.
# Container and VM storage is skipped: a volume or image named after a checkout
# of this repo is not part of the installation.
leftovers() {
  local p

  find /usr /etc /run /var/lib \
    \( -path /usr/local -o -path /run/user -o -path /run/media \
       -o -path /var/lib/pacman -o -path /var/lib/dpkg \
       -o -path /var/lib/docker -o -path /var/lib/containerd \
       -o -path /var/lib/containers -o -path /var/lib/lxc -o -path /var/lib/lxd \
       -o -path /var/lib/machines -o -path /var/lib/libvirt \) -prune \
    -o -iname '*ramsleuth*' -prune -print 2>/dev/null |
    while IFS= read -r p; do
      [[ "$KEEP_KEYS" -eq 1 && "$p" == "$STATE_LIB" ]] || printf '%s\n' "$p"
    done

  [[ -e /opt/ryzen-smu-src ]] && echo /opt/ryzen-smu-src
  grep -qs '^ramsleuth_intel ' /proc/modules && echo "loaded module: ramsleuth_intel"
  getent group ramsleuth >/dev/null 2>&1 && echo "group: ramsleuth"
  pgrep -af '^([^ ]*/)?ramsleuth' 2>/dev/null | sed 's/^/running process: /'

  if [[ "$FOREIGN_SMU" -eq 0 ]]; then
    for p in /usr/src/ryzen_smu-* /var/lib/dkms/ryzen_smu \
             /etc/modules-load.d/ryzen_smu.conf /usr/lib/depmod.d/ryzen_smu.conf \
             /usr/lib/modules/*/updates/dkms/ryzen_smu.ko*; do
      [[ -e "$p" || -L "$p" ]] && printf '%s\n' "$p"
    done
    grep -qs '^ryzen_smu ' /proc/modules && echo "loaded module: ryzen_smu"
  fi
  return 0
}

main() {
  local arg answer rest
  for arg in "$@"; do
    case "$arg" in
      --dry-run) DRY_RUN=1 ;;
      --yes) ASSUME_YES=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  done

  if [[ "$DRY_RUN" -eq 0 && "$(id -u)" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "run this script as root"
    exec sudo bash "${BASH_SOURCE[0]}" "$@"
  fi

  refuse_package_install

  if [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 ]]; then
    printf 'Remove RamSleuth, its DKMS modules, state and group? [y/N] '
    read -r answer || answer=""
    [[ "$answer" == [yY] ]] || { log "aborted — nothing changed"; exit 0; }
  fi

  # Exits non-zero when the unit is already gone, so only call it if present.
  if [[ -e /usr/lib/systemd/system/ramsleuth.service ]]; then
    run systemctl disable --now ramsleuth.service
  fi
  remove_modules
  remove_signing_keys
  remove_files
  if getent group ramsleuth >/dev/null 2>&1; then
    run groupdel ramsleuth
  fi
  run systemctl daemon-reload

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry run — nothing was changed"
    return 0
  fi

  log "checking for leftovers"
  rest="$(leftovers)"
  if [[ -n "$rest" ]]; then
    warn "still present:"
    printf '  %s\n' "${rest//$'\n'/$'\n'  }" >&2
    FAILED=1
  fi

  if [[ "$FAILED" -eq 1 ]]; then
    die "finished with errors — see the warnings above"
  fi
  log "done — no leftovers found"
}

main "$@"
