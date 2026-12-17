#!/bin/bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2026 breakerh (https://github.com/breakerh)
# Free for noncommercial use. Freelance, agency and hosting use is commercial and needs a license: see COMMERCIAL.md
# Nightly backup: one restic repo per site/user + database dumps.
# Installed by restic-setup.sh as /usr/local/sbin/restic-backup.sh.
# Configuration: /root/restic/config (written by restic-setup.sh).
#
#   restic-backup.sh              run the backup
#   restic-backup.sh --list-sites print the sites that would be backed up (name<TAB>path)
#   restic-backup.sh --init       create missing restic repositories (local and/or S3) and exit
#
# Targets (S3_MODE in the config): none = local repos only, copy = local repos + offsite copy to
# S3-compatible storage after every run, only = repos live directly on S3 (no local backup disk).
set -uo pipefail
# cron runs with a minimal PATH; mysqldump/restic may live in /usr/local/bin
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

CONF_DIR=${RESTIC_CONF_DIR:-/root/restic}
MNT=/backup
REQUIRE_MOUNT=1                   # 0 = plain folder instead of a separate disk/mount (not advised)
SITES_MODE=directadmin            # directadmin | basedir | list
SITES_BASE=""                     # basedir mode: every subfolder of this path is a site
SITES_FILE=$CONF_DIR/sites.conf   # list mode: lines "name|/path"
DB_MODE=directadmin               # directadmin | admin | socket | peruser | none
DB_DEFAULTS_FILE=$CONF_DIR/db.cnf         # admin mode: mysql client option file
DB_USERS_FILE=$CONF_DIR/db-users.conf     # peruser mode: lines "database|user|host|password"
DA_MYSQL_CONF=/usr/local/directadmin/conf/mysql.conf
EXCLUDES=$CONF_DIR/excludes.txt
KEEP="--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 1"
S3_MODE=none                      # none | copy | only
S3_BASE=""                        # s3:https://endpoint/bucket/prefix  (one repo per site below it)
S3_ENV=$CONF_DIR/s3.env           # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_DEFAULT_REGION
S3_KEEP=""                        # retention on S3 (default: same as KEEP)
# shellcheck disable=SC1091
[[ -r $CONF_DIR/config ]] && . "$CONF_DIR/config"
[[ -n $S3_KEEP ]] || S3_KEEP=$KEEP
if [[ $S3_MODE != none ]]; then
  # shellcheck disable=SC1090
  [[ -r $S3_ENV ]] && { set -a; . "$S3_ENV"; set +a; }
fi

export RESTIC_PASSWORD_FILE=$CONF_DIR/password
LOG=${RESTIC_LOG:-/var/log/restic-backup.log}
LOCKFILE=${RESTIC_LOCK:-/var/lock/restic-backup.lock}
DUMPDIR=$MNT/mysql-dumps
FAIL=0

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
sanitize() { local s="$1"; s="${s//[^A-Za-z0-9._-]/_}"; printf '%s' "$s"; }

# Prints "name<TAB>path" for every site to back up.
list_sites() {
  local d name path
  case "$SITES_MODE" in
    directadmin)
      for d in /home/*/; do
        [[ -d $d ]] || continue
        name="$(basename "$d")"
        [[ $name == tmp || $name == lost+found ]] && continue
        printf '%s\t%s\n' "$name" "${d%/}"
      done ;;
    basedir)
      for d in "${SITES_BASE%/}"/*/; do
        [[ -d $d ]] || continue
        printf '%s\t%s\n' "$(sanitize "$(basename "$d")")" "${d%/}"
      done ;;
    list)
      [[ -r $SITES_FILE ]] || { echo "sites file $SITES_FILE not readable" >&2; return 1; }
      while IFS='|' read -r name path; do
        name="$(trim "$name")"; path="$(trim "$path")"
        [[ -z $name || $name == \#* ]] && continue
        printf '%s\t%s\n' "$name" "$path"
      done < "$SITES_FILE" ;;
    *) echo "unknown SITES_MODE '$SITES_MODE'" >&2; return 1 ;;
  esac
}

valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# Primary repository of a site: local, or on S3 in "only" mode.
primary_repo() { if [[ $S3_MODE == only ]]; then printf '%s/%s' "$S3_BASE" "$1"; else printf '%s/restic/%s' "$MNT" "$1"; fi; }
s3_repo() { printf '%s/%s' "$S3_BASE" "$1"; }
repo_exists() { restic -r "$1" cat config >/dev/null 2>&1; }
init_repo() { repo_exists "$1" || restic init --repo "$1"; }
# copy mode: the S3 repo is created with the same chunker parameters so deduplication keeps working
init_s3_copy() { # name
  local dst; dst="$(s3_repo "$1")"
  repo_exists "$dst" || restic -r "$dst" init --from-repo "$(primary_repo "$1")" \
    --from-password-file "$RESTIC_PASSWORD_FILE" --copy-chunker-params
}
init_site() { # name
  init_repo "$(primary_repo "$1")" >/dev/null || return 1
  [[ $S3_MODE == copy ]] && { init_s3_copy "$1" >/dev/null || return 1; }
  return 0
}
offsite_copy() { # name: copy mode only
  [[ $S3_MODE == copy ]] || return 0
  local src dst; src="$(primary_repo "$1")"; dst="$(s3_repo "$1")"
  init_s3_copy "$1" >/dev/null || { echo "S3 repo for $1 could not be created"; FAIL=1; return; }
  restic -r "$dst" copy --from-repo "$src" --from-password-file "$RESTIC_PASSWORD_FILE" || FAIL=1
  restic -r "$dst" forget --prune $S3_KEEP || FAIL=1
}

init_repos() {
  local name path
  while IFS=$'\t' read -r name path; do
    valid_name "$name" || { echo "invalid site name '$name', skipped"; continue; }
    init_site "$name" || { echo "FAILED to create repository for $name"; return 1; }
    echo "repo ready: $(primary_repo "$name")"
  done < <(list_sites)
  init_site _mysql && echo "repo ready: $(primary_repo _mysql)"
}

# S3-only needs no backup disk, just a local staging folder for the database dumps.
check_mount() {
  if [[ $S3_MODE == only ]]; then mkdir -p "$MNT"; return 0; fi
  [[ $REQUIRE_MOUNT != 1 && -d $MNT ]] || mountpoint -q "$MNT"
}

case "${1:-}" in
  --list-sites) list_sites; exit $? ;;
  --init) check_mount || { echo "$MNT is not mounted" >&2; exit 1; }; init_repos; exit $? ;;
  "") ;;
  *) echo "usage: $0 [--list-sites|--init]" >&2; exit 2 ;;
esac

check_mount || { echo "$(date) $MNT is not mounted!" >> "$LOG"; exit 1; }
exec >> "$LOG" 2>&1
exec 9>"$LOCKFILE"
flock -n 9 || { echo "$(date) previous run still active, exiting"; exit 1; }
echo "===== $(date) start ====="

# ------------------------------------------------------------------ databases
TMPCNF=""
cleanup() { [[ -n $TMPCNF ]] && rm -f "$TMPCNF"; return 0; }
trap cleanup EXIT

cnf_esc() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '%s' "$s"; }
make_cnf() { # user pass host -> temp client option file in TMPCNF (password never on the command line)
  TMPCNF="$(mktemp "$CONF_DIR/.client.XXXXXX")"
  chmod 600 "$TMPCNF"
  printf '[client]\nuser="%s"\npassword="%s"\nhost="%s"\n' \
    "$(cnf_esc "$1")" "$(cnf_esc "$2")" "$(cnf_esc "${3:-localhost}")" > "$TMPCNF"
}
drop_cnf() { [[ -n $TMPCNF ]] && rm -f "$TMPCNF"; TMPCNF=""; }

DUMP="$(command -v mariadb-dump || command -v mysqldump || true)"
MYSQLC="$(command -v mariadb || command -v mysql || true)"

dump_db() { # cnf db
  local cnf="$1" db="$2" out="$DUMPDIR/current/$2.sql.gz"
  "$DUMP" ${cnf:+--defaults-extra-file="$cnf"} --single-transaction --quick --routines --events --triggers "$db" \
    | gzip -c > "$out.tmp" && mv "$out.tmp" "$out" \
    || { echo "dump of $db FAILED"; rm -f "$out.tmp"; FAIL=1; }
}

dump_all_dbs() { # cnf (empty = default/socket)
  local cnf="$1" db dbs
  dbs="$("$MYSQLC" ${cnf:+--defaults-extra-file="$cnf"} -N -e 'SHOW DATABASES')" \
    || { echo "SHOW DATABASES failed - check the database credentials"; FAIL=1; return; }
  while read -r db; do
    [[ -z $db || $db =~ ^(information_schema|performance_schema|sys)$ ]] && continue
    dump_db "$cnf" "$db"
  done <<<"$dbs"
}

if [[ $DB_MODE != none ]]; then
  if [[ -z $DUMP || -z $MYSQLC ]]; then
    echo "mysqldump/mysql client not found - database dumps SKIPPED"; FAIL=1
  else
    mkdir -p "$DUMPDIR/current"
    rm -f "$DUMPDIR"/current/*.sql.gz
    case "$DB_MODE" in
      directadmin)
        if [[ -r $DA_MYSQL_CONF ]]; then
          make_cnf "$(. "$DA_MYSQL_CONF"; printf '%s' "$user")" "$(. "$DA_MYSQL_CONF"; printf '%s' "$passwd")" localhost
          dump_all_dbs "$TMPCNF"; drop_cnf
        else echo "$DA_MYSQL_CONF not readable"; FAIL=1; fi ;;
      admin)  dump_all_dbs "$DB_DEFAULTS_FILE" ;;
      socket) dump_all_dbs "" ;;
      peruser)
        while IFS='|' read -r db user host pass; do
          db="$(trim "$db")"; [[ -z $db || $db == \#* ]] && continue
          make_cnf "$(trim "$user")" "$pass" "$(trim "$host")"
          dump_db "$TMPCNF" "$db"; drop_cnf
        done < "$DB_USERS_FILE" ;;
      *) echo "unknown DB_MODE '$DB_MODE'"; FAIL=1 ;;
    esac
    n=$(find "$DUMPDIR/current" -name '*.sql.gz' | wc -l)
    echo "database dumps: $n"
    if (( n == 0 )); then echo "no database dumps were created"; FAIL=1; fi
    init_site _mysql || FAIL=1
    if [[ $S3_MODE == only ]]; then dbkeep=$S3_KEEP; else dbkeep=$KEEP; fi
    restic -r "$(primary_repo _mysql)" backup --tag mysql "$DUMPDIR/current" || FAIL=1
    restic -r "$(primary_repo _mysql)" forget --prune $dbkeep || FAIL=1
    offsite_copy _mysql
  fi
fi

# ------------------------------------------------------------------ sites
sites_found=0
while IFS=$'\t' read -r name path; do
  sites_found=$((sites_found + 1))
  if ! valid_name "$name" || [[ $name == _* ]]; then echo "invalid site name '$name', skipped"; FAIL=1; continue; fi
  if [[ ! -d $path ]]; then echo "site $name: $path does not exist, skipped"; FAIL=1; continue; fi
  if [[ $MNT == "$path" || $MNT == "$path"/* || $path == "$MNT"/* ]]; then
    echo "site $name: $path overlaps the backup location $MNT, skipped"; continue
  fi
  repo="$(primary_repo "$name")"
  init_site "$name" || { echo "site $name: repository could not be created"; FAIL=1; continue; }
  exclude_opt=(); [[ -f $EXCLUDES ]] && exclude_opt=(--exclude-file "$EXCLUDES")
  restic -r "$repo" backup "$path" --tag "$name" --one-file-system --exclude-caches "${exclude_opt[@]}" \
    || FAIL=1   # exit 3 = some files unreadable; also counted as a failure
  if [[ $S3_MODE == only ]]; then sitekeep=$S3_KEEP; else sitekeep=$KEEP; fi
  restic -r "$repo" forget --prune $sitekeep || FAIL=1
  offsite_copy "$name"
done < <(list_sites)
(( sites_found > 0 )) || { echo "no sites found (SITES_MODE=$SITES_MODE)"; FAIL=1; }

# ------------------------------------------------------------------ weekly integrity check (Sunday)
if [[ $(date +%u) == 7 ]]; then
  if [[ $S3_MODE == only ]]; then
    # on S3 only metadata is verified (reading all data would cost bandwidth)
    while IFS=$'\t' read -r name path; do
      valid_name "$name" && { restic -r "$(primary_repo "$name")" check || FAIL=1; }
    done < <(list_sites)
    restic -r "$(primary_repo _mysql)" check || FAIL=1
  else
    for r in "$MNT"/restic/*/; do
      restic -r "$r" check --read-data-subset=5% || FAIL=1
    done
  fi
fi

echo "===== $(date) done, fail=$FAIL ====="
exit $FAIL
