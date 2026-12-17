#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2026 breakerh (https://github.com/breakerh)
# Free for noncommercial use. Freelance, agency and hosting use is commercial and needs a license: see COMMERCIAL.md
# restic-setup.sh - interactive (whiptail) restic backup setup for web servers (DirectAdmin, Apache, nginx, ...).
#
# What it does:
#   1. Looks for a usable backup disk and lets you choose. Without a disk you can pick (or create) a
#      folder instead - possible, but not advised - or use S3-compatible storage (AWS, Hetzner, Wasabi,
#      Backblaze B2, MinIO, ...). After choosing a disk/folder it also offers an offsite copy to S3.
#      Formats only an empty disk, after explicit confirmation.
#   2. Installs restic (distro package, or the official binary as fallback) plus jq and whiptail.
#   3. Works out WHAT to back up:
#        - DirectAdmin: every user in /home
#        - otherwise:   scans Apache vhosts / nginx server blocks for document roots,
#                       or you give a base folder (e.g. /home/www, every subfolder = a site),
#                       or you enter the locations by hand
#   4. Works out HOW to dump the databases: DirectAdmin admin, one admin account that sees
#      everything (or local root via the unix socket), or - not advised - credentials per database.
#   5. Installs restic-backup.sh, restic-restore and the exclude list from the folder this script
#      lives in, creates one restic repository per site (+ one for the dumps) and optionally the cron job.
#
# Usage:  ./restic-setup.sh [-m /backup]
#   -m  default mountpoint / folder for the backups (default /backup)
#
# Run as root. Nothing is formatted, mounted or scheduled without asking. Safe to run again.
# A log of what happened is written to /var/log/restic-setup.log.
set -Eeuo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MNT="/backup"
CONF_DIR="/root/restic"
LOGF="/var/log/restic-setup.log"
BT="restic backup setup"
REQUIRE_MOUNT=1
S3_MODE=none          # none | copy (local + offsite copy) | only (S3 is the only target)
S3_BASE=""
export DEBIAN_FRONTEND=noninteractive

# =============================================================== logging + whiptail UI
log()  { printf '%s\n' "$*" >> "$LOGF" 2>/dev/null || true; }
say()  { log "==> $*"; }
info() { log "    $*"; }
warn() { log "WARNING: $*"; }

UH=24; UW=78
ui_dims() {
  local r c
  read -r r c < <(stty size 2>/dev/null || echo "24 80")
  UH=$((r - 3)); UW=$((c - 8))
  ((UH > 30)) && UH=30
  ((UW > 100)) && UW=100
  ((UW < 60)) && UW=60
  return 0
}
lines_of() { printf '%b\n' "$1" | fold -s -w $((UW - 6)) | wc -l | tr -d ' '; }

ui_msg() { # title text
  ui_dims
  whiptail --backtitle "$BT" --title "$1" --msgbox "$2" $(($(lines_of "$2") + 6)) "$UW" 1>&2
}
ui_yesno() { # title text [defaultno]
  ui_dims
  whiptail --backtitle "$BT" --title "$1" ${3:+--defaultno} --yesno "$2" $(($(lines_of "$2") + 6)) "$UW" 1>&2
}
ui_input() { # title text [default] -> stdout
  ui_dims
  whiptail --backtitle "$BT" --title "$1" --inputbox "$2" $(($(lines_of "$2") + 7)) "$UW" "${3:-}" 3>&1 1>&2 2>&3
}
ui_pass() { # title text -> stdout
  ui_dims
  whiptail --backtitle "$BT" --title "$1" --passwordbox "$2" $(($(lines_of "$2") + 7)) "$UW" 3>&1 1>&2 2>&3
}
ui_menu() { # title text tag desc [tag desc ...] -> tag on stdout
  local title="$1" text="$2"; shift 2
  ui_dims
  local n=$(($# / 2)) lh h
  lh=$n; ((lh > UH - 10)) && lh=$((UH - 10)); ((lh < 3)) && lh=3
  h=$(($(lines_of "$text") + lh + 7)); ((h > UH)) && h=$UH
  whiptail --backtitle "$BT" --title "$title" --menu "$text" "$h" "$UW" "$lh" "$@" 3>&1 1>&2 2>&3
}
ui_checklist() { # title text tag desc on|off [...] -> selected tags, one per line
  local title="$1" text="$2"; shift 2
  ui_dims
  local n=$(($# / 3)) lh h
  lh=$n; ((lh > UH - 10)) && lh=$((UH - 10)); ((lh < 3)) && lh=3
  h=$(($(lines_of "$text") + lh + 7)); ((h > UH)) && h=$UH
  whiptail --backtitle "$BT" --title "$title" --separate-output --checklist "$text" "$h" "$UW" "$lh" "$@" 3>&1 1>&2 2>&3
}
ui_text() { # title file
  ui_dims
  whiptail --backtitle "$BT" --title "$1" --scrolltext --textbox "$2" "$UH" "$UW" 1>&2
}
ui_info() { # text (non-blocking)
  ui_dims
  whiptail --backtitle "$BT" --title "Working" --infobox "$1" 7 "$UW" 1>&2 || true
}

die() {
  log "ERROR: $*"
  if command -v whiptail >/dev/null 2>&1 && [[ -t 1 ]]; then ui_msg "Error" "$*" || true
  else printf 'ERROR: %s\n' "$*" >&2; fi
  exit 1
}

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
sanitize() { local s="$1"; s="${s//[^A-Za-z0-9._-]/_}"; printf '%s' "$s"; }

run_step() { # description cmd...   runs with output in the log; shows the tail on failure
  local desc="$1"; shift
  ui_info "$desc ..."
  log "--- $desc: $*"
  if "$@" >>"$LOGF" 2>&1; then return 0; fi
  local t; t="$(mktemp /tmp/restic-setup-err.XXXXXX)"
  tail -30 "$LOGF" > "$t"
  ui_text "FAILED: $desc" "$t"
  rm -f "$t"
  return 1
}

# =============================================================== disk scan
CAND_DEV=(); CAND_KIND=(); CAND_DESC=(); SKIPPED=()

classify() { # dev size model fstype note
  local dev="$1" size="$2" model="$3" fstype="$4" note="$5"
  case "$fstype" in
    "")
      CAND_DEV+=("$dev"); CAND_KIND+=("empty")
      CAND_DESC+=("$dev $size $model - EMPTY, needs formatting ($note)") ;;
    ext2|ext3|ext4|xfs)
      CAND_DEV+=("$dev"); CAND_KIND+=("fs")
      CAND_DESC+=("$dev $size $model - has $fstype ($note)") ;;
    *)
      SKIPPED+=("$dev ($size $model, $note): contains '$fstype'") ;;
  esac
}

scan_devices() {
  CAND_DEV=(); CAND_KIND=(); CAND_DESC=(); SKIPPED=()
  local disk size model name type dsize fstype children
  while read -r disk; do
    [[ -n "$disk" ]] || continue
    size="$(lsblk -dnro SIZE "$disk")"
    model="$(lsblk -dno MODEL "$disk" | sed 's/ *$//')"

    # anything mounted (or swap) anywhere in this disk's tree -> in use
    if lsblk -nro MOUNTPOINT "$disk" | grep -q .; then
      SKIPPED+=("$disk ($size $model): in use")
      continue
    fi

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
  return 0
}

# A folder instead of a disk. Returns 1 to go back to the menu.
choose_folder() {
  local p free same text
  p="$(ui_input "Backup folder" "Enter the folder for the backups (it is created if needed).\n\nNOT ADVISED: a folder on the same disk is lost together with your data when the disk fails or the server is lost. It only protects against deleted or corrupted files." "$MNT")" || return 1
  p="${p%/}"
  [[ "$p" == /* && "$p" != "" ]] || { ui_msg "Invalid path" "Please enter an absolute path such as /backup."; return 1; }
  [[ -e "$p" && ! -d "$p" ]] && { ui_msg "Invalid path" "$p exists but is not a directory."; return 1; }
  if [[ ! -d "$p" ]]; then
    ui_yesno "Create folder?" "$p does not exist.\n\nCreate it?" || return 1
    mkdir -p "$p"
  fi
  chmod 700 "$p" 2>/dev/null || true

  if mountpoint -q "$p"; then
    MNT="$p"; REQUIRE_MOUNT=1; USE_EXISTING=1
    return 0
  fi

  free="$(df -h --output=avail "$p" | tail -1 | tr -d ' ')"
  same=0; [[ "$(stat -c %d "$p")" == "$(stat -c %d /)" ]] && same=1
  if ((same)); then
    text="$p is NOT a separate disk or mount: it lives on the same disk as the system."
  else
    text="$p is on a separate filesystem but is not a mountpoint of its own, so it cannot be checked at backup time."
  fi
  ui_yesno "Not advised" "$text\n\nIf this disk or server is lost, the backups are lost with it. Use an attached disk, or copy the repositories elsewhere afterwards (restic copy / rsync).\n\nFree space: $free\n\nUse this folder anyway?" no || return 1
  MNT="$p"; REQUIRE_MOUNT=0; USE_EXISTING=1
  return 0
}

choose_target() {
  local choice prompt i
  local -a items
  while true; do
    scan_devices
    items=()
    for i in "${!CAND_DEV[@]}"; do items+=("d$i" "${CAND_DESC[$i]}"); done
    items+=("folder" "Use a folder on this server (NOT advised)" \
            "s3" "S3-compatible storage (offsite, no local disk needed)" "rescan" "Scan again")
    if ((${#CAND_DEV[@]} == 0)); then
      prompt="No unused disk or partition was found.\n\nRecommended: attach a new disk to this server (for example in your hypervisor) and choose 'Scan again'. It usually shows up as /dev/sdb or /dev/vdb; if not, try: echo '- - -' | tee /sys/class/scsi_host/host*/scan\n\nOr use a folder - possible, but not advised."
    else
      prompt="Where should the backups go? A separate disk is strongly recommended."
    fi
    prompt+="\n\nS3-compatible storage (AWS, Hetzner, Wasabi, Backblaze B2, MinIO, ...) is also possible, either on its own or as an offsite copy next to a local disk."
    for i in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do prompt+="\n  skipped: $i"; done

    if ! choice="$(ui_menu "Backup target" "$prompt" "${items[@]}")"; then
      ui_yesno "Quit" "Quit the setup?" && exit 0
      continue
    fi
    case "$choice" in
      rescan) continue ;;
      folder) choose_folder && return 0 ;;
      s3) if configure_s3; then
            S3_MODE=only; MNT="/var/lib/restic-backup"; REQUIRE_MOUNT=0; USE_EXISTING=1
            return 0
          fi ;;
      d*) TARGET_DEV="${CAND_DEV[${choice#d}]}"; TARGET_KIND="${CAND_KIND[${choice#d}]}"; return 0 ;;
    esac
  done
}

format_device() {
  local dev="$1" typed
  typed="$(ui_input "Format $dev?" "$dev is EMPTY and will be formatted as ext4.\n\nALL DATA ON IT WILL BE LOST.\n\nType the device path ($dev) to confirm:" "")" || die "Cancelled; nothing was changed."
  [[ "$typed" == "$dev" ]] || die "Confirmation did not match; nothing was changed."
  run_step "Formatting $dev as ext4" bash -c "wipefs -a '$dev' && mkfs.ext4 -q -L restic-backup '$dev'" || die "Formatting failed."
  if command -v udevadm >/dev/null; then udevadm settle || true; fi
}

inspect_existing_fs() {
  local dev="$1" tmp content used choice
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
    info "$dev has a filesystem and looks empty ($used used). Using it as is."
    return 0
  fi
  choice="$(ui_menu "$dev already contains data" "$used used. Contents:\n$(printf '%s\n' "$content" | sed 's/^/  /')" \
    use "Use it as is (existing data is kept; restic only adds its own folders)" \
    format "FORMAT it (destroys the data)" \
    quit "Quit")" || exit 0
  case "$choice" in
    use) return 0 ;;
    format) format_device "$dev" ;;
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
    [[ "$cur_uuid" == "$uuid" ]] || die "$MNT is already a mountpoint of something else ($src). Choose another mountpoint with -m."
  else
    [[ -z "$(ls -A "$MNT")" ]] || die "$MNT is not empty; choose another mountpoint with -m."
    if ! grep -q "UUID=$uuid" /etc/fstab; then
      cp -a /etc/fstab "/etc/fstab.bak-restic-$(date +%Y%m%d%H%M%S)"
      printf 'UUID=%s %s auto defaults,nofail 0 2\n' "$uuid" "$MNT" >> /etc/fstab
      info "Added to /etc/fstab (UUID=$uuid -> $MNT, nofail)."
      if command -v systemctl >/dev/null; then systemctl daemon-reload || true; fi
    fi
    mount "$MNT" || mount "$dev" "$MNT" || die "Mounting $dev on $MNT failed."
  fi

  # grow the filesystem if the underlying device was enlarged
  fstype="$(findmnt -no FSTYPE "$MNT")"
  case "$fstype" in
    ext2|ext3|ext4) resize2fs "$dev" >/dev/null 2>&1 || true ;;
    xfs) xfs_growfs "$MNT" >/dev/null 2>&1 || true ;;
  esac
  info "Mounted: $(df -h --output=source,size,avail "$MNT" | tail -1)"
}

# Asks (after a disk/folder was chosen) whether to also copy the backups to S3 (offsite).
offer_s3_copy() {
  if [[ "$S3_MODE" == copy && -n "$S3_BASE" && -r "$CONF_DIR/s3.env" ]]; then
    ui_yesno "Offsite copy" "An offsite copy to S3 is already configured:\n\n  $S3_BASE\n\nKeep these settings?" && return 0
  fi
  S3_MODE=none
  ui_yesno "Offsite copy (recommended)" "Also copy the backups to S3-compatible storage?\n\nA local disk does not protect against losing the server or the hypervisor. After every backup run the snapshots are copied to your S3 bucket (AWS, Hetzner, Wasabi, Backblaze B2, MinIO, ...), encrypted with the same repository password." || return 0
  if configure_s3; then S3_MODE=copy; fi
}

setup_disk() {
  TARGET_DEV=""; TARGET_KIND=""; USE_EXISTING=0
  if [[ -r "$CONF_DIR/config" ]]; then
    local old oldreq olds3 oldbase
    old="$(. "$CONF_DIR/config"; printf '%s' "${MNT:-}")"
    oldreq="$(. "$CONF_DIR/config"; printf '%s' "${REQUIRE_MOUNT:-1}")"
    olds3="$(. "$CONF_DIR/config"; printf '%s' "${S3_MODE:-none}")"
    oldbase="$(. "$CONF_DIR/config"; printf '%s' "${S3_BASE:-}")"
    if [[ "$olds3" == only && -n "$oldbase" ]]; then
      if ui_yesno "Existing configuration" "The backups are configured to go directly to S3:\n\n  $oldbase\n\nKeep using it?"; then
        MNT="$old"; REQUIRE_MOUNT=0; S3_MODE=only; S3_BASE="$oldbase"
        mkdir -p "$MNT/mysql-dumps"; chmod 700 "$MNT" "$MNT/mysql-dumps"
        return 0
      fi
    elif [[ -n "$old" && -d "$old" ]] && { [[ "$oldreq" == 0 ]] || mountpoint -q "$old"; }; then
      if ui_yesno "Existing configuration" "A backup location is already configured:\n\n  $old\n\nKeep using it?"; then
        MNT="$old"; REQUIRE_MOUNT="$oldreq"; S3_MODE="$olds3"; S3_BASE="$oldbase"
        mkdir -p "$MNT/restic" "$MNT/mysql-dumps"; chmod 700 "$MNT" "$MNT/restic" "$MNT/mysql-dumps"
        offer_s3_copy
        return 0
      fi
    fi
  fi

  say "Looking for a backup target"
  choose_target
  if [[ "$S3_MODE" == only ]]; then
    info "Backups go directly to $S3_BASE; dumps are staged in $MNT"
    mkdir -p "$MNT/mysql-dumps"; chmod 700 "$MNT" "$MNT/mysql-dumps"
    return 0
  fi
  if ((USE_EXISTING)); then
    info "Using existing path $MNT (REQUIRE_MOUNT=$REQUIRE_MOUNT)."
  else
    case "$TARGET_KIND" in
      empty) format_device "$TARGET_DEV" ;;
      fs)    inspect_existing_fs "$TARGET_DEV" ;;
    esac
    ui_info "Mounting $TARGET_DEV on $MNT ..."
    mount_target "$TARGET_DEV"
    REQUIRE_MOUNT=1
  fi
  mkdir -p "$MNT/restic" "$MNT/mysql-dumps"
  chmod 700 "$MNT" "$MNT/restic" "$MNT/mysql-dumps"
  offer_s3_copy
}

# S3-compatible storage: asks for endpoint, bucket, keys; stores them in s3.env and tests the login.
configure_s3() {
  local endpoint bucket prefix region key secret out rc
  endpoint="$(ui_input "S3 storage" "Endpoint URL of the S3-compatible service, including https://\n\nExamples:\n  https://s3.eu-central-1.amazonaws.com   (AWS)\n  https://fsn1.your-objectstorage.com     (Hetzner)\n  https://s3.eu-central-2.wasabisys.com   (Wasabi)\n  https://s3.eu-central-003.backblazeb2.com (Backblaze B2)\n  https://minio.example.com               (MinIO)" "${S3_ENDPOINT:-https://s3.amazonaws.com}")" || return 1
  endpoint="${endpoint%/}"
  [[ "$endpoint" == http://* || "$endpoint" == https://* ]] || { ui_msg "Invalid endpoint" "The endpoint must start with https:// (or http://)."; return 1; }
  [[ "$endpoint" == http://* ]] && { ui_yesno "Unencrypted connection" "http:// sends data unencrypted over the network (restic itself encrypts the backup, but credentials and metadata are exposed).\n\nContinue anyway?" no || return 1; }
  bucket="$(ui_input "S3 storage" "Bucket name (it must already exist):" "")" || return 1
  [[ "$bucket" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { ui_msg "Invalid bucket" "Please enter a valid bucket name."; return 1; }
  prefix="$(ui_input "S3 storage" "Folder (prefix) inside the bucket. One repository per site is created below it.\n\nUse a separate prefix per server." "$(hostname -s)")" || return 1
  prefix="${prefix#/}"; prefix="${prefix%/}"
  region="$(ui_input "S3 storage" "Region (optional - AWS needs it, many others do not), e.g. eu-central-1:" "")" || return 1
  key="$(ui_input "S3 storage" "Access key ID:" "")" || return 1
  secret="$(ui_pass "S3 storage" "Secret access key:")" || return 1
  [[ -n "$key" && -n "$secret" ]] || { ui_msg "Missing keys" "Access key and secret key are required."; return 1; }

  ( umask 077
    {
      printf 'AWS_ACCESS_KEY_ID=%q\n' "$key"
      printf 'AWS_SECRET_ACCESS_KEY=%q\n' "$secret"
      if [[ -n "$region" ]]; then printf 'AWS_DEFAULT_REGION=%q\n' "$region"; fi
    } > "$CONF_DIR/s3.env" )
  chmod 600 "$CONF_DIR/s3.env"
  S3_BASE="s3:$endpoint/$bucket${prefix:+/$prefix}"

  # Probe: opening a repository that does not exist yet answers "key does not exist" when the
  # endpoint, bucket and keys are fine, and something else (access denied, no such bucket, ...) when not.
  ui_info "Testing the connection to $S3_BASE ..."
  rc=0
  out="$( ( set -a; . "$CONF_DIR/s3.env"; set +a
            RESTIC_PASSWORD_FILE="$CONF_DIR/password" timeout 90 restic -r "$S3_BASE/_probe" cat config ) 2>&1 )" || rc=$?
  log "S3 probe rc=$rc: $out"
  if ((rc == 0)) || { grep -qiE 'key does not exist|NoSuchKey' <<<"$out" \
        && ! grep -qiE 'NoSuchBucket|bucket does not exist|Access ?Denied|SignatureDoesNotMatch|InvalidAccessKeyId' <<<"$out"; }; then
    ui_msg "S3 works" "Connection OK:\n\n  $S3_BASE"
    return 0
  fi
  local t; t="$(mktemp /tmp/restic-s3-err.XXXXXX)"; printf '%s\n' "$out" > "$t"
  ui_text "S3 connection FAILED (check endpoint, bucket, keys, region)" "$t"; rm -f "$t"
  ui_yesno "Save anyway?" "The connection test failed. Save these S3 settings anyway?" no && return 0
  return 1
}

# =============================================================== packages
install_restic_binary() {
  # Fallback: official release binary from GitHub, checksum verified.
  local arch ver base tmp
  case "$(uname -m)" in
    x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; armv7l) arch=arm ;;
    *) die "Unsupported architecture $(uname -m) for the restic binary." ;;
  esac
  command -v curl >/dev/null || die "curl is required to download restic."
  command -v bunzip2 >/dev/null || die "bunzip2 (bzip2 package) is required to unpack restic."
  tmp="$(mktemp -d /tmp/restic-dl.XXXXXX)"
  ver="$(curl -fsSL https://api.github.com/repos/restic/restic/releases/latest | grep -m1 '"tag_name"' | sed -E 's/.*"v([^"]+)".*/\1/')"
  [[ -n "$ver" ]] || die "Could not determine the latest restic version."
  base="https://github.com/restic/restic/releases/download/v$ver"
  info "Downloading restic $ver ($arch) from github.com/restic/restic"
  curl -fsSL -o "$tmp/restic.bz2" "$base/restic_${ver}_linux_${arch}.bz2"
  curl -fsSL -o "$tmp/SHA256SUMS" "$base/SHA256SUMS"
  ( cd "$tmp" && grep " restic_${ver}_linux_${arch}.bz2\$" SHA256SUMS | sed "s/ restic_.*/  restic.bz2/" | sha256sum -c - >/dev/null ) \
    || die "Checksum verification of the restic download failed."
  bunzip2 -f "$tmp/restic.bz2"
  install -m 755 "$tmp/restic" /usr/local/bin/restic
  rm -rf "$tmp"
}

install_packages() {
  say "Checking packages"
  local need=()
  command -v jq >/dev/null || need+=(jq)
  command -v openssl >/dev/null || need+=(openssl)
  command -v restic >/dev/null || need+=(restic)

  if ((${#need[@]})); then
    info "Installing: ${need[*]}"
    case "$PM" in
      apt) run_step "Installing ${need[*]}" bash -c "apt-get update -qq; apt-get install -y ${need[*]}" || true ;;
      dnf) run_step "Installing ${need[*]}" bash -c "rpm -q epel-release >/dev/null 2>&1 || dnf install -y epel-release; dnf install -y ${need[*]}" || true ;;
      *)   warn "Unknown package manager." ;;
    esac
  fi
  if ! command -v restic >/dev/null; then
    run_step "Downloading the official restic binary" install_restic_binary || die "restic could not be installed."
  fi
  local c
  for c in jq openssl; do
    command -v "$c" >/dev/null || die "$c is missing and could not be installed; install it manually."
  done
  info "restic $(restic version | awk '{print $2}')"
}

ensure_whiptail() {
  command -v whiptail >/dev/null && return 0
  echo "Installing whiptail (needed for the menus) ..."
  case "$PM" in
    apt) apt-get update -qq >/dev/null 2>&1 || true; apt-get install -y whiptail >/dev/null 2>&1 || true ;;
    dnf) dnf install -y newt >/dev/null 2>&1 || true ;;
  esac
  command -v whiptail >/dev/null || die "whiptail is missing and could not be installed (apt install whiptail / dnf install newt)."
}

# =============================================================== sites
APACHE_AWK='
{ line=$0; sub(/^[ \t]+/,"",line) }
line=="" || line ~ /^#/ { next }
tolower(substr(line,1,12))=="<virtualhost" { inv=1; sn=""; dr=""; next }
tolower(substr(line,1,13))=="</virtualhost" { if (dr!="" && dr !~ /\$/) print (sn==""?"-":sn) "|" dr; inv=0; next }
inv {
  n=split(line,a,/[ \t]+/); k=tolower(a[1])
  if (k=="servername" && sn=="") sn=a[2]
  else if (k=="documentroot" && dr=="") { dr=a[2]; gsub(/"/,"",dr) }
}'

NGINX_AWK='
{ line=$0; sub(/#.*/,"",line); gsub(/^[ \t]+/,"",line); gsub(/[ \t]+$/,"",line); if (line=="") next
  before=depth
  if (!insrv && line ~ /^server[ \t]*\{/) { insrv=1; srvdepth=before; sn=""; dr="" }
  else if (insrv && before==srvdepth+1) {
    n=split(line,a,/[ \t;]+/)
    if (a[1]=="server_name" && sn=="") { for (i=2;i<=n;i++) if (a[i]!="" && a[i]!="_") { sn=a[i]; break } }
    else if (a[1]=="root" && dr=="") dr=a[2]
  }
  o=gsub(/\{/,"{",line); c=gsub(/\}/,"}",line); depth+=o-c
  if (insrv && depth<=srvdepth) { if (dr!="" && dr !~ /\$/) print (sn==""?"-":sn) "|" dr; insrv=0 }
}'

# Prints "servername|docroot" for every Apache vhost / nginx server block found.
discover_vhosts() {
  local f
  for f in /etc/apache2/sites-enabled/* /etc/httpd/conf.d/*.conf /etc/httpd/sites-enabled/* \
           /etc/httpd/vhost.d/*.conf /etc/apache2/conf-enabled/*.conf; do
    [[ -f "$f" ]] && awk "$APACHE_AWK" "$f"
  done
  if command -v nginx >/dev/null && nginx -T >/dev/null 2>&1; then
    nginx -T 2>/dev/null | awk "$NGINX_AWK"
  else
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
      [[ -f "$f" ]] && awk "$NGINX_AWK" "$f"
    done
  fi
  return 0
}

# A docroot like /home/www/site/public_html is usually one folder inside the site:
# back up the parent so application code outside the docroot is included.
site_root() {
  local d="${1%/}" parent base
  parent="$(dirname "$d")"; base="$(basename "$d")"
  case "$base" in
    public|public_html|httpdocs|htdocs|web|www)
      case "$parent" in
        /|/var|/var/www|/srv|/home|/opt|/usr/share/nginx|/usr/share/nginx/html) ;;
        *) d="$parent" ;;
      esac ;;
  esac
  printf '%s' "$d"
}

# stdin: "servername|docroot" lines. stdout: "name|path" lines (placeholders commented out).
build_site_list() {
  local sn dr root name base i n j skip
  local -a names=() paths=() notes=()
  while IFS='|' read -r sn dr; do
    [[ -n "$dr" && -d "$dr" ]] || continue
    root="$(site_root "$dr")"
    if [[ "$sn" == "-" || -z "$sn" ]]; then base="$(basename "$root")"; else base="$sn"; fi
    name="$(sanitize "$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')")"
    skip=0
    for ((i=0; i<${#paths[@]}; i++)); do [[ "${paths[$i]}" == "$root" ]] && skip=1; done
    ((skip)) && continue
    n="$name"; j=2
    while printf '%s\n' "${names[@]+"${names[@]}"}" | grep -qx -- "$n"; do n="$name-$j"; j=$((j+1)); done
    names+=("$n"); paths+=("$root")
    case "$root" in
      /var/www/html|/usr/share/nginx/html|/usr/share/nginx/www)
        # only a placeholder if the vhost has no name or the folder holds nothing but index*.html
        if [[ "$sn" == "-" || -z "$sn" ]] || ! find "$root" -mindepth 1 -maxdepth 1 ! -name 'index*.html' 2>/dev/null | grep -q .; then
          notes+=("default placeholder page")
        else notes+=(""); fi ;;
      *) notes+=("") ;;
    esac
  done
  # drop paths that lie inside another detected path (one repo already covers them)
  for ((i=0; i<${#paths[@]}; i++)); do
    skip=0
    for ((j=0; j<${#paths[@]}; j++)); do
      [[ $i -ne $j && "${paths[$i]}" == "${paths[$j]}"/* ]] && skip=1
    done
    ((skip)) && continue
    if [[ -n "${notes[$i]}" ]]; then printf '#%s|%s   # %s\n' "${names[$i]}" "${paths[$i]}" "${notes[$i]}"
    else printf '%s|%s\n' "${names[$i]}" "${paths[$i]}"; fi
  done
  return 0
}

edit_file() {
  local ed="${EDITOR:-}"
  [[ -n "$ed" ]] || { command -v nano >/dev/null && ed=nano || ed=vi; }
  "$ed" "$1"
}

sites_from_scan() {
  local tmp c
  tmp="$(mktemp /tmp/restic-sites.XXXXXX)"
  discover_vhosts | sort -u | build_site_list > "$tmp"
  if ! grep -qv '^#' "$tmp"; then
    ui_msg "Nothing found" "No Apache or nginx virtual hosts with a document root were found."
    rm -f "$tmp"; return 1
  fi
  {
    echo "# name|path  - one restic repository per line. Lines starting with # are ignored."
    echo "# Generated from the Apache/nginx configuration. Edit freely."
    cat "$tmp"
  } > "$CONF_DIR/sites.conf"
  rm -f "$tmp"; chmod 600 "$CONF_DIR/sites.conf"

  select_sites || return 1
  while true; do
    c="$(ui_menu "Sites" "Selection saved in $CONF_DIR/sites.conf" \
      accept "Continue with these sites" \
      select "Change the selection (tick or untick sites)" \
      add "Add a location that was not found" \
      edit "Edit the list in a text editor (rename repositories, change paths)" \
      base "Use a base folder instead" \
      manual "Start over and enter the locations manually")" || return 1
    case "$c" in
      accept)
        if grep -qv '^[[:space:]]*#\|^[[:space:]]*$' "$CONF_DIR/sites.conf"; then SITES_MODE=list; return 0; fi
        ui_msg "Empty list" "No sites are selected." ;;
      select) select_sites || true ;;
      add) add_site ;;
      edit) edit_file "$CONF_DIR/sites.conf" ;;
      base) return 1 ;;
      manual) sites_manual || true; return 0 ;;
    esac
  done
}

# Checklist over sites.conf (commented lines show up unticked). Rewrites the file with the selection.
select_sites() {
  local line name path on rest sel
  local -a names=() paths=() items=()
  while IFS= read -r line; do
    [[ -z "${line// }" || "$line" == "# name|path"* || "$line" == "# Generated"* ]] && continue
    on=on; [[ "$line" == \#* ]] && { on=off; line="${line#\#}"; }
    line="${line%%   #*}"
    name="${line%%|*}"; path="${line#*|}"
    [[ "$name" == "$line" || -z "$name" ]] && continue
    names+=("$name"); paths+=("$path"); items+=("$name" "$path" "$on")
  done < "$CONF_DIR/sites.conf"
  ((${#names[@]})) || { ui_msg "Nothing to select" "The list is empty."; return 1; }
  sel="$(ui_checklist "Sites to back up" "Space = tick/untick, Enter = confirm. Every ticked site becomes its own restic repository (name = repository, right = folder)." "${items[@]}")" || return 1
  {
    echo "# name|path  - one restic repository per line. Lines starting with # are ignored."
    local i
    for i in "${!names[@]}"; do
      if printf '%s\n' "$sel" | grep -qxF -- "${names[$i]}"; then printf '%s|%s\n' "${names[$i]}" "${paths[$i]}"
      else printf '#%s|%s\n' "${names[$i]}" "${paths[$i]}"; fi
    done
  } > "$CONF_DIR/sites.conf"
  chmod 600 "$CONF_DIR/sites.conf"
}

add_site() {
  local p name def
  p="$(ui_input "Add a location" "Absolute path to back up:" "")" || return 0
  p="${p%/}"; [[ -n "$p" ]] || return 0
  [[ -d "$p" ]] || { ui_msg "Not found" "$p is not a directory."; return 0; }
  def="$(sanitize "$(basename "$p")")"
  name="$(ui_input "Repository name" "Name for $p (letters, digits . _ -):" "$def")" || return 0
  printf '%s|%s\n' "$(sanitize "${name:-$def}")" "$p" >> "$CONF_DIR/sites.conf"
}

sites_from_base() {
  local p d list n
  while true; do
    p="$(ui_input "Base folder" "Folder that contains the sites (for example /home/www).\nEvery subfolder becomes its own repository." "/home/www")" || return 1
    p="${p%/}"
    [[ -d "$p" ]] || { ui_msg "Not found" "$p is not a directory."; continue; }
    list=""; n=0
    for d in "$p"/*/; do
      [[ -d "$d" ]] || continue
      n=$((n+1)); ((n <= 15)) && list+="  $(basename "$d")\n"
    done
    ((n == 0)) && { ui_msg "Empty" "$p has no subfolders."; continue; }
    ((n > 15)) && list+="  ... and $((n-15)) more\n"
    if ui_yesno "Use $p?" "These subfolders will be backed up as separate sites:\n\n${list}\nNew subfolders are picked up automatically. Use $p?"; then
      SITES_MODE=basedir; SITES_BASE="$p"; return 0
    fi
  done
}

sites_manual() {
  local p name def
  echo "# name|path  - one restic repository per line. Lines starting with # are ignored." > "$CONF_DIR/sites.conf"
  chmod 600 "$CONF_DIR/sites.conf"
  while true; do
    p="$(ui_input "Add a location" "Absolute path to back up (leave empty or Cancel when done):" "")" || break
    p="${p%/}"; [[ -z "$p" ]] && break
    [[ -d "$p" ]] || { ui_msg "Not found" "$p is not a directory."; continue; }
    def="$(sanitize "$(basename "$p")")"
    name="$(ui_input "Repository name" "Name for $p (letters, digits . _ -):" "$def")" || continue
    printf '%s|%s\n' "$(sanitize "${name:-$def}")" "$p" >> "$CONF_DIR/sites.conf"
  done
  if ! grep -qv '^#' "$CONF_DIR/sites.conf"; then ui_msg "Nothing entered" "No locations were entered."; return 1; fi
  SITES_MODE=list
}

configure_sites() {
  SITES_MODE=""; SITES_BASE=""
  local c
  if ((DA)); then
    if ui_yesno "DirectAdmin detected" "DirectAdmin was found. Back up every user in /home as its own repository?"; then
      SITES_MODE=directadmin; return 0
    fi
  fi
  while [[ -z "$SITES_MODE" ]]; do
    c="$(ui_menu "What should be backed up?" "How do you want to find the sites?" \
      scan "Scan the Apache / nginx configuration for sites" \
      base "Give a base folder (every subfolder is a site, e.g. /home/www)" \
      manual "Enter the locations manually")" || { ui_yesno "Quit" "Quit the setup?" && exit 0; continue; }
    case "$c" in
      scan) sites_from_scan || { ui_msg "Base folder" "Choose a base folder instead."; sites_from_base || true; } ;;
      base) sites_from_base || true ;;
      manual) sites_manual || true ;;
    esac
  done
}

# =============================================================== databases
DBC=""; DB_MODE="none"

cnf_esc() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '%s' "$s"; }
write_cnf() { # file user pass host
  ( umask 077
    printf '[client]\nuser="%s"\npassword="%s"\nhost="%s"\n' \
      "$(cnf_esc "$2")" "$(cnf_esc "$3")" "$(cnf_esc "${4:-localhost}")" > "$1" )
}
db_ok() { # option-file-or-empty  -> can we log in?
  "$DBC" ${1:+--defaults-extra-file="$1"} -N -e 'SELECT 1' >/dev/null 2>&1
}

db_admin() {
  local host user pass tmp n
  if db_ok ""; then
    if ui_yesno "Local root login" "Logging in as root over the local unix socket works (no password needed).\n\nUse it for the database dumps?"; then
      DB_MODE=socket; return 0
    fi
  fi
  while true; do
    host="$(ui_input "Database admin" "Database host:" "localhost")" || return 1
    user="$(ui_input "Database admin" "Admin user (must be able to see ALL databases, e.g. root):" "root")" || return 1
    pass="$(ui_pass "Database admin" "Password for $user:")" || return 1
    tmp="$(mktemp "$CONF_DIR/.probe.XXXXXX")"; write_cnf "$tmp" "$user" "$pass" "${host:-localhost}"
    if db_ok "$tmp"; then
      mv "$tmp" "$CONF_DIR/db.cnf"; chmod 600 "$CONF_DIR/db.cnf"
      n="$("$DBC" --defaults-extra-file="$CONF_DIR/db.cnf" -N -e 'SHOW DATABASES' | wc -l)"
      ui_msg "Login works" "Credentials stored in $CONF_DIR/db.cnf (only root can read it).\n\nDatabases visible to this account: $n"
      DB_MODE=admin; return 0
    fi
    rm -f "$tmp"
    ui_yesno "Login failed" "The login did not work. Try again?" || return 1
  done
}

db_peruser() {
  local db user pass host tmp added=0
  ui_yesno "Not advised" "Per-database credentials are NOT advised:\n\n- passwords are stored in plain text in $CONF_DIR/db-users.conf (root-only)\n- new databases are not picked up automatically\n- users without EVENT / TRIGGER / SHOW VIEW privileges give incomplete dumps\n\nContinue anyway?" no || return 1
  echo "# database|user|host|password" > "$CONF_DIR/db-users.conf"; chmod 600 "$CONF_DIR/db-users.conf"
  while true; do
    db="$(ui_input "Add a database" "Database name (leave empty or Cancel when done):" "")" || break
    [[ -z "$db" ]] && break
    user="$(ui_input "Add a database" "User for $db:" "")" || continue
    host="$(ui_input "Add a database" "Host for $db:" "localhost")" || continue
    pass="$(ui_pass "Add a database" "Password for $user:")" || continue
    tmp="$(mktemp "$CONF_DIR/.probe.XXXXXX")"; write_cnf "$tmp" "$user" "$pass" "${host:-localhost}"
    if "$DBC" --defaults-extra-file="$tmp" -N -e "USE \`${db//\`/}\`" >/dev/null 2>&1; then
      printf '%s|%s|%s|%s\n' "$db" "$user" "${host:-localhost}" "$pass" >> "$CONF_DIR/db-users.conf"
      added=$((added+1))
    else
      ui_msg "Failed" "Could not open $db with that user; it was not added."
    fi
    rm -f "$tmp"
  done
  ((added > 0)) || { ui_msg "Nothing added" "No databases were added."; return 1; }
  DB_MODE=peruser
}

configure_db() {
  DB_MODE=none
  DBC="$(command -v mariadb || command -v mysql || true)"
  if [[ -z "$DBC" ]] || { ! command -v mariadb-dump >/dev/null && ! command -v mysqldump >/dev/null; }; then
    ui_msg "No database tools" "No MariaDB/MySQL client tools (mysql + mysqldump) were found, so database dumps will be skipped.\n\nInstall the client package (mariadb-client / mysql-client) and run this setup again to enable them."
    return 0
  fi
  if ((DA)); then
    local tmp u p
    u="$(. /usr/local/directadmin/conf/mysql.conf; printf '%s' "$user")"
    p="$(. /usr/local/directadmin/conf/mysql.conf; printf '%s' "$passwd")"
    tmp="$(mktemp "$CONF_DIR/.probe.XXXXXX")"; write_cnf "$tmp" "$u" "$p" localhost
    if db_ok "$tmp"; then
      rm -f "$tmp"
      if ui_yesno "DirectAdmin database login" "The DirectAdmin admin login ($u) works.\n\nUse it for the database dumps?"; then DB_MODE=directadmin; return 0; fi
    else
      rm -f "$tmp"; ui_msg "DirectAdmin" "The DirectAdmin admin login from mysql.conf does not work."
    fi
  fi
  local c
  while true; do
    c="$(ui_menu "Databases" "How should the databases be dumped?" \
      admin "One admin account that can see every database (recommended)" \
      peruser "Separate credentials per database (NOT advised)" \
      none "No database dumps")" || { ui_yesno "Quit" "Quit the setup?" && exit 0; continue; }
    case "$c" in
      admin) db_admin && return 0 ;;
      peruser) db_peruser && return 0 ;;
      none) DB_MODE=none; return 0 ;;
    esac
  done
}

# =============================================================== config + install
configure_retention() {
  K_D=7; K_W=4; K_M=6; K_Y=1
  if ui_yesno "Retention" "How many snapshots are kept per repository?\n\nDefault: $K_D daily, $K_W weekly, $K_M monthly, $K_Y yearly.\n\nChange this?" no; then
    local v
    while true; do
      K_D="$(ui_input "Retention" "Daily snapshots to keep:" "$K_D")" || break
      K_W="$(ui_input "Retention" "Weekly snapshots to keep:" "$K_W")" || break
      K_M="$(ui_input "Retention" "Monthly snapshots to keep:" "$K_M")" || break
      K_Y="$(ui_input "Retention" "Yearly snapshots to keep:" "$K_Y")" || break
      for v in "$K_D" "$K_W" "$K_M" "$K_Y"; do
        [[ "$v" =~ ^[0-9]+$ ]] || { ui_msg "Invalid" "Retention values must be numbers."; continue 2; }
      done
      break
    done
  fi
}

write_config() {
  {
    echo "# Written by restic-setup.sh - read by restic-backup.sh and restic-restore"
    printf 'MNT=%q\n' "$MNT"
    printf 'REQUIRE_MOUNT=%q\n' "$REQUIRE_MOUNT"
    printf 'SITES_MODE=%q\n' "$SITES_MODE"
    printf 'SITES_BASE=%q\n' "$SITES_BASE"
    printf 'DB_MODE=%q\n' "$DB_MODE"
    printf 'S3_MODE=%q\n' "$S3_MODE"
    printf 'S3_BASE=%q\n' "$S3_BASE"
    printf 'KEEP=%q\n' "--keep-daily $K_D --keep-weekly $K_W --keep-monthly $K_M --keep-yearly $K_Y"
  } > "$CONF_DIR/config"
  chmod 600 "$CONF_DIR/config"
}

install_file() { # src dst mode
  if [[ -f "$SRC_DIR/$1" ]]; then install -m "$3" "$SRC_DIR/$1" "$2"; info "$2"
  else warn "$SRC_DIR/$1 not found - skipped."; fi
}

main() {
  local opt
  while getopts "m:h" opt; do
    case "$opt" in
      m) MNT="${OPTARG%/}" ;;
      *) sed -n '5,26p' "${BASH_SOURCE[0]}"; exit 0 ;;
    esac
  done
  [[ $EUID -eq 0 ]] || { echo "ERROR: run this script as root." >&2; exit 1; }
  command -v lsblk >/dev/null || { echo "ERROR: lsblk not found (util-linux required)." >&2; exit 1; }
  : >> "$LOGF" 2>/dev/null || true
  log "===== restic-setup $(date) ====="

  PM=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    case " ${ID:-} ${ID_LIKE:-} " in
      *" debian "*|*" ubuntu "*) PM="apt" ;;
      *" rhel "*|*" fedora "*|*" centos "*|*" almalinux "*|*" rocky "*) PM="dnf" ;;
    esac
  fi
  DA=0
  [[ -r /usr/local/directadmin/conf/mysql.conf ]] && DA=1

  ensure_whiptail
  mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"

  ui_msg "Welcome" "This setup prepares restic backups:\n\n  - a backup disk or folder, and/or S3-compatible storage\n  - one repository per site / user\n  - database dumps\n  - nightly schedule and a restore menu\n\nOS: ${PRETTY_NAME:-unknown}   DirectAdmin: $([[ $DA == 1 ]] && echo yes || echo no)\n\nNothing is formatted, mounted or scheduled without asking." || exit 0

  install_packages

  say "Repository password"
  local pw_new=0
  if [[ ! -f "$CONF_DIR/password" ]]; then
    openssl rand -base64 32 > "$CONF_DIR/password"; chmod 600 "$CONF_DIR/password"; pw_new=1
  fi

  setup_disk
  configure_sites
  configure_db
  configure_retention
  write_config

  ui_info "Installing scripts ..."
  install_file restic-backup.sh /usr/local/sbin/restic-backup.sh 700
  install_file restic-restore   /usr/local/sbin/restic-restore   700
  if [[ -f "$CONF_DIR/excludes.txt" ]] && ! cmp -s "$SRC_DIR/restic-excludes.txt" "$CONF_DIR/excludes.txt"; then
    install -m 600 "$SRC_DIR/restic-excludes.txt" "$CONF_DIR/excludes.txt.new"
    info "Existing excludes kept; new version saved as $CONF_DIR/excludes.txt.new"
  else
    install_file restic-excludes.txt "$CONF_DIR/excludes.txt" 600
  fi

  run_step "Creating the restic repositories" /usr/local/sbin/restic-backup.sh --init || die "Creating the repositories failed (see $LOGF)."

  local cron_state="not installed"
  if [[ -f /etc/cron.d/restic-backup ]]; then
    cron_state="already present (left untouched)"
  elif ui_yesno "Nightly schedule" "Run the backup every night at 02:30?\n\n(/etc/cron.d/restic-backup)"; then
    echo '30 2 * * * root /usr/local/sbin/restic-backup.sh' > /etc/cron.d/restic-backup
    chmod 644 /etc/cron.d/restic-backup
    cron_state="installed (02:30 daily)"
  fi

  local summary folder_note="" base_note="" s3_note="none"
  ((REQUIRE_MOUNT)) || folder_note="  (plain folder - NOT advised)"
  case "$S3_MODE" in
    copy) s3_note="offsite copy to $S3_BASE" ;;
    only) s3_note="S3 only: $S3_BASE (dumps staged in $MNT)"; folder_note="" ;;
  esac
  [[ -n "$SITES_BASE" ]] && base_note=" ($SITES_BASE)"
  summary="Backup location : $MNT$folder_note
S3 / offsite    : $s3_note
Sites           : $SITES_MODE$base_note
Databases       : $DB_MODE
Retention       : $K_D daily, $K_W weekly, $K_M monthly, $K_Y yearly
Cron            : $cron_state

Password        : $CONF_DIR/password
Config          : $CONF_DIR/config  (edit or rerun this setup to change)
Backup          : /usr/local/sbin/restic-backup.sh   (log: /var/log/restic-backup.log)
Restore         : restic-restore
Excludes        : $CONF_DIR/excludes.txt
Setup log       : $LOGF"
  if ((pw_new)); then
    summary+="

NEW repository password created: SAVE $CONF_DIR/password ELSEWHERE TOO (password manager). Without it a restore is impossible."
  fi
  ui_msg "Setup complete" "$summary" || true
  clear 2>/dev/null || true
  echo "Setup complete."
  printf '%s\n' "$summary"
}

# allow sourcing for tests without running
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
