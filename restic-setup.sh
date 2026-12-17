#!/usr/bin/env bash
# restic-setup.sh - interactive restic backup setup for a DirectAdmin server.
#
# What it does:
#   1. Scans for a usable backup disk and lets you choose (or tells you what to add first).
#   2. Formats it (only if empty, only after explicit confirmation), mounts it, adds it to /etc/fstab.
#   3. Installs restic (+ jq, whiptail), creates the password file and one restic repo per user
#      in /home plus one for the database dumps.
#   4. Installs restic-backup.sh, restic-restore and the exclude list (taken from the folder
#      this script lives in) and optionally the nightly cron job.
#
# Usage:  ./restic-setup.sh [-m /backup]
#   -m  mountpoint for the backup disk (default /backup)
#
# Run as root. Nothing is formatted or mounted without asking.
set -Eeuo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MNT="/backup"
CONF_DIR="/root/restic"

while getopts "m:h" opt; do
  case "$opt" in
    m) MNT="${OPTARG%/}" ;;
    *) sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
  esac
done

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

ask_yes() { # ask_yes "question" -> 0 on yes (default no)
  local a
  read -r -p "$1 [y/N] " a
  [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

[[ $EUID -eq 0 ]] || die "Run this script as root."
command -v lsblk >/dev/null || die "lsblk not found (util-linux required)."

# ---------------------------------------------------------------- environment
PM=""
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  case " ${ID:-} ${ID_LIKE:-} " in
    *" debian "*|*" ubuntu "*) PM="apt" ;;
    *" rhel "*|*" fedora "*|*" centos "*|*" almalinux "*|*" rocky "*) PM="dnf" ;;
  esac
fi
[[ -n "$PM" ]] || warn "Unknown distribution; packages (restic, jq, whiptail) must be installed manually."

say "Checking environment"
if [[ -r /usr/local/directadmin/conf/mysql.conf ]]; then
  info "DirectAdmin detected."
else
  warn "No DirectAdmin found (/usr/local/directadmin/conf/mysql.conf missing)."
  warn "The database dumps in restic-backup.sh will fail on this server."
  ask_yes "Continue anyway?" || exit 1
fi

# ---------------------------------------------------------------- disk scan
CAND_DEV=(); CAND_KIND=(); CAND_DESC=(); SKIPPED=()

scan_devices() {
  CAND_DEV=(); CAND_KIND=(); CAND_DESC=(); SKIPPED=()
  local disk size model name type dsize fstype
  while read -r disk; do
    [[ -n "$disk" ]] || continue
    size="$(lsblk -dnro SIZE "$disk")"
    model="$(lsblk -dno MODEL "$disk" | sed 's/ *$//')"

    # Anything mounted (or swap) anywhere in this disk's tree -> in use.
    if lsblk -nro MOUNTPOINT "$disk" | grep -q .; then
      SKIPPED+=("$disk ($size $model): in use, has a mounted filesystem or swap")
      continue
    fi

    local children
    children="$(lsblk -nrpo NAME,TYPE,SIZE,FSTYPE "$disk" | tail -n +2)"
    if [[ -z "$children" ]]; then
      fstype="$(lsblk -dnro FSTYPE "$disk")"
      classify "$disk" "$size" "$model" "$fstype" "whole disk"
    else
      while read -r name type dsize fstype; do
        [[ "$type" == "part" ]] || continue
        classify "$name" "$dsize" "$model" "$fstype" "partition of $disk"
      done <<<"$children"
    fi
  done < <(lsblk -dnpro NAME,TYPE | awk '$2=="disk"{print $1}')
}

classify() { # dev size model fstype note
  local dev="$1" size="$2" model="$3" fstype="$4" note="$5"
  case "$fstype" in
    "")
      CAND_DEV+=("$dev"); CAND_KIND+=("empty")
      CAND_DESC+=("$dev  $size  $model  [$note]  EMPTY - no filesystem, would need formatting") ;;
    ext2|ext3|ext4|xfs)
      CAND_DEV+=("$dev"); CAND_KIND+=("fs")
      CAND_DESC+=("$dev  $size  $model  [$note]  has $fstype filesystem (can be used as is)") ;;
    *)
      SKIPPED+=("$dev ($size $model, $note): contains '$fstype' - not offered") ;;
  esac
}

choose_target() {
  local i choice
  while true; do
    scan_devices
    echo
    say "Available block devices"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL
    echo
    if ((${#CAND_DEV[@]} == 0)); then
      warn "No unused disk or partition found."
      for i in "${SKIPPED[@]}"; do info "skipped: $i"; done
      cat <<EOF

    Attach a new disk to this server first (for example via your hypervisor),
    then press Enter to scan again. A new disk usually shows up as /dev/sdb or
    /dev/vdb. If it does not appear, try:
        echo '- - -' | tee /sys/class/scsi_host/host*/scan
    Alternatively enter the path of a directory that is already mounted on
    separate storage (NFS, another mount, ...).

EOF
      read -r -p "[Enter] = rescan, [p] = use an existing path, [q] = quit: " choice
    else
      say "Choose the backup target"
      for i in "${!CAND_DEV[@]}"; do printf '  %d) %s\n' "$((i+1))" "${CAND_DESC[$i]}"; done
      for i in "${SKIPPED[@]}"; do info "skipped: $i"; done
      echo "  r) rescan   p) use an existing, already mounted path   q) quit"
      read -r -p "Choice: " choice
    fi

    case "$choice" in
      q|Q) exit 0 ;;
      p|P) use_existing_path && return 0 ;;
      r|R|"") continue ;;
      *[!0-9]*) warn "Invalid choice." ;;
      *)
        if ((choice >= 1 && choice <= ${#CAND_DEV[@]})); then
          TARGET_DEV="${CAND_DEV[$((choice-1))]}"
          TARGET_KIND="${CAND_KIND[$((choice-1))]}"
          return 0
        fi
        warn "Invalid choice." ;;
    esac
  done
}

use_existing_path() {
  local p
  read -r -p "Path of the existing backup location: " p
  p="${p%/}"
  [[ -d "$p" ]] || { warn "$p is not a directory."; return 1; }
  if ! mountpoint -q "$p"; then
    warn "$p is not a mountpoint; backups would land on the same disk as the data."
    ask_yes "Use it anyway?" || return 1
  fi
  MNT="$p"; USE_EXISTING=1
  return 0
}

# ---------------------------------------------------------------- prepare + mount
format_device() {
  local dev="$1" typed
  echo
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL "$dev"
  warn "$dev will be formatted as ext4. ALL DATA ON IT WILL BE LOST."
  read -r -p "Type the device path ($dev) to confirm: " typed
  [[ "$typed" == "$dev" ]] || die "Confirmation did not match; nothing was changed."
  wipefs -a "$dev" >/dev/null
  mkfs.ext4 -q -L restic-backup "$dev"
  command -v udevadm >/dev/null && udevadm settle || true
}

inspect_existing_fs() {
  local dev="$1" tmp content used choice line
  tmp="$(mktemp -d /tmp/restic-probe.XXXXXX)"
  if mount -o ro "$dev" "$tmp" 2>/dev/null; then
    content="$(ls -A "$tmp" | grep -v '^lost+found$' | head -10 || true)"
    used="$(df -h --output=used "$tmp" | tail -1 | tr -d ' ')"
    umount "$tmp"
  else
    content="(could not mount read-only to inspect)"; used="?"
  fi
  rmdir "$tmp"

  if [[ -z "$content" ]]; then
    info "$dev has a filesystem and looks empty ($used used). It will be used as is."
    return 0
  fi
  warn "$dev already contains data ($used used):"
  while read -r line; do printf '      %s\n' "$line"; done <<<"$content"
  echo "  u) use it as is (existing data is kept; restic only adds its own folders)"
  echo "  f) FORMAT it (destroys the data)"
  echo "  q) quit"
  read -r -p "Choice: " choice
  case "$choice" in
    u|U) return 0 ;;
    f|F) format_device "$dev" ;;
    *) exit 0 ;;
  esac
}

mount_target() {
  local dev="$1" uuid cur_uuid src fstype
  uuid="$(blkid -s UUID -o value "$dev")"
  [[ -n "$uuid" ]] || die "No UUID found on $dev."
  mkdir -p "$MNT"

  if mountpoint -q "$MNT"; then
    src="$(findmnt -no SOURCE "$MNT")"
    cur_uuid="$(blkid -s UUID -o value "$src" 2>/dev/null || true)"
    [[ "$cur_uuid" == "$uuid" ]] || die "$MNT is already a mountpoint of something else ($src)."
    info "$MNT is already mounted from $dev."
  else
    [[ -z "$(ls -A "$MNT")" ]] || die "$MNT is not empty; choose another mountpoint with -m."
    if ! grep -q "UUID=$uuid" /etc/fstab; then
      cp -a /etc/fstab "/etc/fstab.bak-restic-$(date +%Y%m%d%H%M%S)"
      printf 'UUID=%s %s auto defaults,nofail 0 2\n' "$uuid" "$MNT" >> /etc/fstab
      info "Added to /etc/fstab (UUID=$uuid -> $MNT, nofail)."
      command -v systemctl >/dev/null && systemctl daemon-reload || true
    else
      info "UUID already present in /etc/fstab."
    fi
    mount "$MNT" || mount "$dev" "$MNT" || die "Mounting $dev on $MNT failed."
  fi

  # Grow the filesystem if the underlying device was enlarged.
  fstype="$(findmnt -no FSTYPE "$MNT")"
  case "$fstype" in
    ext2|ext3|ext4) resize2fs "$dev" >/dev/null 2>&1 || true ;;
    xfs) xfs_growfs "$MNT" >/dev/null 2>&1 || true ;;
  esac
  info "Mounted: $(df -h --output=source,size,avail "$MNT" | tail -1)"
}

# ---------------------------------------------------------------- main
TARGET_DEV=""; TARGET_KIND=""; USE_EXISTING=0

say "Looking for a backup disk"
choose_target

if ((USE_EXISTING)); then
  info "Using existing path $MNT (not touching fstab or formatting)."
else
  case "$TARGET_KIND" in
    empty) format_device "$TARGET_DEV" ;;
    fs)    inspect_existing_fs "$TARGET_DEV" ;;
  esac
  say "Mounting $TARGET_DEV on $MNT"
  mount_target "$TARGET_DEV"
fi

mkdir -p "$MNT/restic" "$MNT/mysql-dumps"
chmod 700 "$MNT" "$MNT/restic" "$MNT/mysql-dumps"

# ---------------------------------------------------------------- packages
say "Installing packages"
install_pkgs() {
  case "$PM" in
    apt) apt-get update -qq && apt-get install -y restic jq whiptail ;;
    dnf) dnf install -y epel-release && dnf install -y restic jq newt ;;
    *)   return 1 ;;
  esac
}
if ! { command -v restic && command -v jq && command -v whiptail; } >/dev/null 2>&1; then
  install_pkgs || die "Install restic, jq and whiptail manually and run this script again."
fi
info "restic $(restic version | awk '{print $2}')"

# ---------------------------------------------------------------- config + password
say "Configuration"
mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
printf 'MNT=%q\n' "$MNT" > "$CONF_DIR/config"
if [[ ! -f "$CONF_DIR/password" ]]; then
  openssl rand -base64 32 > "$CONF_DIR/password"
  chmod 600 "$CONF_DIR/password"
  warn "New repository password created in $CONF_DIR/password."
  warn "SAVE IT ELSEWHERE TOO (password manager). Without it a restore is impossible."
else
  info "Keeping existing $CONF_DIR/password."
fi

# ---------------------------------------------------------------- install scripts
say "Installing scripts"
install_file() { # src dst mode
  if [[ -f "$SRC_DIR/$1" ]]; then
    install -m "$3" "$SRC_DIR/$1" "$2"; info "$2"
  else
    warn "$SRC_DIR/$1 not found - skipped."
  fi
}
install_file restic-backup.sh /usr/local/sbin/restic-backup.sh 700
install_file restic-restore   /usr/local/sbin/restic-restore   700
if [[ -f "$CONF_DIR/excludes.txt" ]] && ! cmp -s "$SRC_DIR/restic-excludes.txt" "$CONF_DIR/excludes.txt"; then
  install -m 600 "$SRC_DIR/restic-excludes.txt" "$CONF_DIR/excludes.txt.new"
  info "Existing excludes kept; new version saved as $CONF_DIR/excludes.txt.new"
else
  install_file restic-excludes.txt "$CONF_DIR/excludes.txt" 600
fi

# ---------------------------------------------------------------- repositories
say "Initialising repositories"
export RESTIC_PASSWORD_FILE="$CONF_DIR/password"
init_repo() {
  [[ -f "$1/config" ]] || { restic init --repo "$1" >/dev/null && info "created $1"; }
}
for d in /home/*/; do
  u="$(basename "$d")"
  [[ "$u" == "tmp" || "$u" == "lost+found" ]] && continue
  init_repo "$MNT/restic/$u"
done
init_repo "$MNT/restic/_mysql"

# ---------------------------------------------------------------- cron
say "Nightly schedule"
if [[ -f /etc/cron.d/restic-backup ]]; then
  info "/etc/cron.d/restic-backup already exists; left untouched."
elif ask_yes "Install the nightly cron job at 02:30?"; then
  echo '30 2 * * * root /usr/local/sbin/restic-backup.sh' > /etc/cron.d/restic-backup
  chmod 644 /etc/cron.d/restic-backup
  info "Installed /etc/cron.d/restic-backup"
else
  info "Skipped. Install later with:"
  info "  echo '30 2 * * * root /usr/local/sbin/restic-backup.sh' > /etc/cron.d/restic-backup"
fi

cat <<EOF

Done.
  Backup disk : $MNT
  Password    : $CONF_DIR/password   (store a copy elsewhere!)
  Backup      : /usr/local/sbin/restic-backup.sh   (log: /var/log/restic-backup.log)
  Restore     : restic-restore
  Excludes    : $CONF_DIR/excludes.txt
EOF
