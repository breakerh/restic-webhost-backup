#!/usr/bin/env bash
# restic-setup.sh - interactive restic backup setup for web servers (DirectAdmin, Apache, nginx, ...).
#
# What it does:
#   1. Scans for a usable backup disk and lets you choose (or tells you what to add first).
#      Formats it only if empty and only after explicit confirmation; mounts it; adds it to /etc/fstab.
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
#   -m  mountpoint for the backup disk (default /backup)
#
# Run as root. Nothing is formatted, mounted or scheduled without asking. Safe to run again.
set -Eeuo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MNT="/backup"
CONF_DIR="/root/restic"

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

ask_yes() { local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]; }
ask_yes_default() { local a; read -r -p "$1 [Y/n] " a; [[ ! "$a" =~ ^[Nn]([Oo])?$ ]]; }
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
sanitize() { local s="$1"; s="${s//[^A-Za-z0-9._-]/_}"; printf '%s' "$s"; }

# =============================================================== disk scan
CAND_DEV=(); CAND_KIND=(); CAND_DESC=(); SKIPPED=()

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

scan_devices() {
  CAND_DEV=(); CAND_KIND=(); CAND_DESC=(); SKIPPED=()
  local disk size model name type dsize fstype children
  while read -r disk; do
    [[ -n "$disk" ]] || continue
    size="$(lsblk -dnro SIZE "$disk")"
    model="$(lsblk -dno MODEL "$disk" | sed 's/ *$//')"

    # anything mounted (or swap) anywhere in this disk's tree -> in use
    if lsblk -nro MOUNTPOINT "$disk" | grep -q .; then
      SKIPPED+=("$disk ($size $model): in use, has a mounted filesystem or swap")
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
      for i in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do info "skipped: $i"; done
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
      for i in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do info "skipped: $i"; done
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

format_device() {
  local dev="$1" typed
  echo
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL "$dev"
  warn "$dev will be formatted as ext4. ALL DATA ON IT WILL BE LOST."
  read -r -p "Type the device path ($dev) to confirm: " typed
  [[ "$typed" == "$dev" ]] || die "Confirmation did not match; nothing was changed."
  wipefs -a "$dev" >/dev/null
  mkfs.ext4 -q -L restic-backup "$dev"
  if command -v udevadm >/dev/null; then udevadm settle || true; fi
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
      if command -v systemctl >/dev/null; then systemctl daemon-reload || true; fi
    else
      info "UUID already present in /etc/fstab."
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

setup_disk() {
  TARGET_DEV=""; TARGET_KIND=""; USE_EXISTING=0
  if [[ -r "$CONF_DIR/config" ]]; then
    local old
    old="$(. "$CONF_DIR/config"; printf '%s' "${MNT:-}")"
    if [[ -n "$old" ]] && mountpoint -q "$old"; then
      info "Existing configuration found: backup disk mounted at $old."
      if ask_yes_default "Keep using it?"; then MNT="$old"; USE_EXISTING=1; return 0; fi
    fi
  fi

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
  command -v whiptail >/dev/null || need+=("$([[ "$PM" == dnf ]] && echo newt || echo whiptail)")
  command -v openssl >/dev/null || need+=(openssl)
  command -v restic >/dev/null || need+=(restic)

  if ((${#need[@]})); then
    info "Installing: ${need[*]}"
    case "$PM" in
      apt) apt-get update -qq || true; apt-get install -y "${need[@]}" || true ;;
      dnf) rpm -q epel-release >/dev/null 2>&1 || dnf install -y epel-release || true
           dnf install -y "${need[@]}" || true ;;
      *)   warn "Unknown package manager." ;;
    esac
  fi
  if ! command -v restic >/dev/null; then
    warn "restic is not available as a package here; installing the official binary instead."
    install_restic_binary
  fi
  for c in jq whiptail openssl; do
    command -v "$c" >/dev/null || die "$c is missing and could not be installed; install it manually."
  done
  info "restic $(restic version | awk '{print $2}')"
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
      /var/www/html|/usr/share/nginx/html|/usr/share/nginx/www) notes+=("default placeholder page") ;;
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
  local tmp
  tmp="$(mktemp /tmp/restic-sites.XXXXXX)"
  discover_vhosts | sort -u | build_site_list > "$tmp"
  if ! grep -qv '^#' "$tmp"; then
    warn "No Apache or nginx virtual hosts with a document root were found."
    rm -f "$tmp"; return 1
  fi
  {
    echo "# name|path  - one restic repository per line. Lines starting with # are ignored."
    echo "# Generated from the Apache/nginx configuration. Edit freely."
    cat "$tmp"
  } > "$CONF_DIR/sites.conf"
  rm -f "$tmp"; chmod 600 "$CONF_DIR/sites.conf"
  echo; say "Sites found in the web server configuration"
  grep -v '^# name' "$CONF_DIR/sites.conf" | sed 's/^/    /'
  echo
  while true; do
    read -r -p "[a] accept  [e] edit the list  [b] use a base folder instead  [m] enter manually: " c
    case "$c" in
      a|A|"") SITES_MODE=list; return 0 ;;
      e|E) edit_file "$CONF_DIR/sites.conf"; grep -qv '^[[:space:]]*#\|^[[:space:]]*$' "$CONF_DIR/sites.conf" && { SITES_MODE=list; return 0; }
           warn "The list is empty." ;;
      b|B) return 1 ;;
      m|M) SITES_MODE=manual; return 0 ;;
    esac
  done
}

sites_from_base() {
  local p d
  while true; do
    read -r -p "Base folder that contains the sites (e.g. /home/www): " p
    p="${p%/}"
    [[ -d "$p" ]] || { warn "$p is not a directory."; continue; }
    echo "Every subfolder becomes its own repository:"
    for d in "$p"/*/; do [[ -d "$d" ]] && printf '    %s\n' "$(basename "$d")"; done
    if ask_yes_default "Use $p as base folder? (new subfolders are picked up automatically)"; then
      SITES_MODE=basedir; SITES_BASE="$p"; return 0
    fi
  done
}

sites_manual() {
  local p name
  {
    echo "# name|path  - one restic repository per line. Lines starting with # are ignored."
  } > "$CONF_DIR/sites.conf"
  say "Enter the locations to back up (empty path = done)"
  while true; do
    read -r -p "Path: " p
    p="${p%/}"; [[ -z "$p" ]] && break
    [[ -d "$p" ]] || { warn "$p is not a directory."; continue; }
    read -r -p "Name for this repository [$(sanitize "$(basename "$p")")]: " name
    name="${name:-$(sanitize "$(basename "$p")")}"
    printf '%s|%s\n' "$(sanitize "$name")" "$p" >> "$CONF_DIR/sites.conf"
  done
  chmod 600 "$CONF_DIR/sites.conf"
  grep -qv '^#' "$CONF_DIR/sites.conf" || die "No locations entered."
  SITES_MODE=list
}

configure_sites() {
  SITES_MODE=""; SITES_BASE=""
  say "What should be backed up?"
  if ((DA)); then
    info "DirectAdmin detected: one repository per user in /home."
    if ask_yes_default "Use the DirectAdmin defaults?"; then SITES_MODE=directadmin; return 0; fi
  fi
  echo "  1) scan the Apache / nginx configuration for sites"
  echo "  2) give a base folder (every subfolder is a site, e.g. /home/www)"
  echo "  3) enter the locations manually"
  local c
  while [[ -z "$SITES_MODE" ]]; do
    read -r -p "Choice [1]: " c
    case "${c:-1}" in
      1) sites_from_scan || { info "Falling back to a base folder."; sites_from_base; } ;;
      2) sites_from_base ;;
      3) sites_manual ;;
      *) warn "Invalid choice." ;;
    esac
    [[ "$SITES_MODE" == manual ]] && { SITES_MODE=""; sites_manual; }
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
  if db_ok ""; then
    info "Local root login over the unix socket works (no password needed)."
    if ask_yes_default "Use it for the dumps?"; then DB_MODE=socket; return 0; fi
  fi
  local host user pass tmp
  while true; do
    read -r -p "Database host [localhost]: " host; host="${host:-localhost}"
    read -r -p "Admin user (must see ALL databases, e.g. root): " user
    read -r -s -p "Password: " pass; echo
    tmp="$(mktemp "$CONF_DIR/.probe.XXXXXX")"; write_cnf "$tmp" "$user" "$pass" "$host"
    if db_ok "$tmp"; then
      mv "$tmp" "$CONF_DIR/db.cnf"; chmod 600 "$CONF_DIR/db.cnf"
      info "Login works; credentials stored in $CONF_DIR/db.cnf (0600)."
      info "Databases visible: $("$DBC" --defaults-extra-file="$CONF_DIR/db.cnf" -N -e 'SHOW DATABASES' | wc -l)"
      DB_MODE=admin; return 0
    fi
    rm -f "$tmp"
    warn "Login failed."
    ask_yes "Try again?" || { DB_MODE=none; return 1; }
  done
}

db_peruser() {
  warn "Per-database credentials are NOT advised: passwords are stored in plain text in"
  warn "$CONF_DIR/db-users.conf (root-only), new databases are not picked up automatically,"
  warn "and users without the EVENT/SHOW VIEW/TRIGGER privileges give incomplete dumps."
  ask_yes "Continue?" || return 1
  local db user pass host tmp
  : > "$CONF_DIR/db-users.conf"; chmod 600 "$CONF_DIR/db-users.conf"
  echo "# database|user|host|password" >> "$CONF_DIR/db-users.conf"
  while true; do
    read -r -p "Database name (empty = done): " db
    [[ -z "$db" ]] && break
    read -r -p "User: " user
    read -r -p "Host [localhost]: " host; host="${host:-localhost}"
    read -r -s -p "Password: " pass; echo
    tmp="$(mktemp "$CONF_DIR/.probe.XXXXXX")"; write_cnf "$tmp" "$user" "$pass" "$host"
    if "$DBC" --defaults-extra-file="$tmp" -N -e "USE \`${db//\`/}\`" >/dev/null 2>&1; then
      printf '%s|%s|%s|%s\n' "$db" "$user" "$host" "$pass" >> "$CONF_DIR/db-users.conf"
      info "ok: $db"
    else
      warn "Could not open $db with that user; not added."
    fi
    rm -f "$tmp"
  done
  grep -qv '^#' "$CONF_DIR/db-users.conf" || { warn "No databases added."; return 1; }
  DB_MODE=peruser
}

configure_db() {
  DB_MODE=none
  say "Databases"
  DBC="$(command -v mariadb || command -v mysql || true)"
  if [[ -z "$DBC" ]] || { ! command -v mariadb-dump >/dev/null && ! command -v mysqldump >/dev/null; }; then
    warn "No MariaDB/MySQL client tools (mysql + mysqldump) found; database dumps will be skipped."
    warn "Install the client package (mariadb-client / mysql-client) and run this setup again."
    return 0
  fi
  if ((DA)); then
    local tmp u p
    u="$(. /usr/local/directadmin/conf/mysql.conf; printf '%s' "$user")"
    p="$(. /usr/local/directadmin/conf/mysql.conf; printf '%s' "$passwd")"
    tmp="$(mktemp "$CONF_DIR/.probe.XXXXXX")"; write_cnf "$tmp" "$u" "$p" localhost
    if db_ok "$tmp"; then
      rm -f "$tmp"
      info "DirectAdmin admin login ($u) works."
      if ask_yes_default "Use it for the database dumps?"; then DB_MODE=directadmin; return 0; fi
    else
      rm -f "$tmp"; warn "The DirectAdmin admin login from mysql.conf does not work."
    fi
  fi
  echo "  1) one admin account that can see every database (recommended)"
  echo "  2) separate credentials per database (not advised)"
  echo "  3) no database dumps"
  local c
  while true; do
    read -r -p "Choice [1]: " c
    case "${c:-1}" in
      1) db_admin && return 0 ;;
      2) db_peruser && return 0 ;;
      3) DB_MODE=none; return 0 ;;
      *) warn "Invalid choice." ;;
    esac
  done
}

# =============================================================== config + install
configure_retention() {
  K_D=7; K_W=4; K_M=6; K_Y=1
  say "Retention (how many snapshots to keep per repository)"
  info "Default: $K_D daily, $K_W weekly, $K_M monthly, $K_Y yearly"
  if ask_yes "Change it?"; then
    read -r -p "Daily   [$K_D]: " a; K_D="${a:-$K_D}"
    read -r -p "Weekly  [$K_W]: " a; K_W="${a:-$K_W}"
    read -r -p "Monthly [$K_M]: " a; K_M="${a:-$K_M}"
    read -r -p "Yearly  [$K_Y]: " a; K_Y="${a:-$K_Y}"
    for v in "$K_D" "$K_W" "$K_M" "$K_Y"; do [[ "$v" =~ ^[0-9]+$ ]] || die "Retention values must be numbers."; done
  fi
}

write_config() {
  {
    echo "# Written by restic-setup.sh - read by restic-backup.sh and restic-restore"
    printf 'MNT=%q\n' "$MNT"
    printf 'SITES_MODE=%q\n' "$SITES_MODE"
    printf 'SITES_BASE=%q\n' "$SITES_BASE"
    printf 'DB_MODE=%q\n' "$DB_MODE"
    printf 'KEEP=%q\n' "--keep-daily $K_D --keep-weekly $K_W --keep-monthly $K_M --keep-yearly $K_Y"
  } > "$CONF_DIR/config"
  chmod 600 "$CONF_DIR/config"
}

install_file() { # src dst mode
  if [[ -f "$SRC_DIR/$1" ]]; then install -m "$3" "$SRC_DIR/$1" "$2"; info "$2"
  else warn "$SRC_DIR/$1 not found - skipped."; fi
}

main() {
  while getopts "m:h" opt; do
    case "$opt" in
      m) MNT="${OPTARG%/}" ;;
      *) sed -n '2,24p' "${BASH_SOURCE[0]}"; exit 0 ;;
    esac
  done
  [[ $EUID -eq 0 ]] || die "Run this script as root."
  command -v lsblk >/dev/null || die "lsblk not found (util-linux required)."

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

  say "Environment"
  info "OS: ${PRETTY_NAME:-unknown}   package manager: ${PM:-unknown}   DirectAdmin: $([[ $DA == 1 ]] && echo yes || echo no)"

  mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
  setup_disk
  install_packages
  configure_sites
  configure_db
  configure_retention
  write_config

  say "Repository password"
  if [[ ! -f "$CONF_DIR/password" ]]; then
    openssl rand -base64 32 > "$CONF_DIR/password"; chmod 600 "$CONF_DIR/password"
    warn "New repository password created in $CONF_DIR/password."
    warn "SAVE IT ELSEWHERE TOO (password manager). Without it a restore is impossible."
  else
    info "Keeping existing $CONF_DIR/password."
  fi

  say "Installing scripts"
  install_file restic-backup.sh /usr/local/sbin/restic-backup.sh 700
  install_file restic-restore   /usr/local/sbin/restic-restore   700
  if [[ -f "$CONF_DIR/excludes.txt" ]] && ! cmp -s "$SRC_DIR/restic-excludes.txt" "$CONF_DIR/excludes.txt"; then
    install -m 600 "$SRC_DIR/restic-excludes.txt" "$CONF_DIR/excludes.txt.new"
    info "Existing excludes kept; new version saved as $CONF_DIR/excludes.txt.new"
  else
    install_file restic-excludes.txt "$CONF_DIR/excludes.txt" 600
  fi

  say "Creating repositories"
  /usr/local/sbin/restic-backup.sh --init | sed 's/^/    /'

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
  Sites       : $SITES_MODE$( [[ -n "$SITES_BASE" ]] && echo " ($SITES_BASE)" )   (preview: restic-backup.sh --list-sites)
  Databases   : $DB_MODE
  Password    : $CONF_DIR/password   (store a copy elsewhere!)
  Config      : $CONF_DIR/config  (edit + rerun setup to change)
  Backup      : /usr/local/sbin/restic-backup.sh   (log: /var/log/restic-backup.log)
  Restore     : restic-restore
  Excludes    : $CONF_DIR/excludes.txt
EOF
}

# allow sourcing for tests without running
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
