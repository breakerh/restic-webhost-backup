#!/bin/bash
# Nightly backup: one restic repo per user + MySQL dumps. Installed by restic-setup.sh as /usr/local/sbin/restic-backup.sh
set -uo pipefail

MNT=/backup
[[ -r /root/restic/config ]] && . /root/restic/config   # written by restic-setup.sh
export RESTIC_PASSWORD_FILE=/root/restic/password
LOG=/var/log/restic-backup.log
DUMPDIR=$MNT/mysql-dumps
FAIL=0

mountpoint -q $MNT || { echo "$(date) $MNT is not mounted!" >> $LOG; exit 1; }
exec >> $LOG 2>&1
echo "===== $(date) start ====="

# Retention: 7 daily, 4 weekly, 6 monthly, 1 yearly
KEEP="--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 1"

# 1) MySQL dumps (one gzip file per database) in a separate folder
mkdir -p $DUMPDIR/current
rm -f $DUMPDIR/current/*.sql.gz
# DirectAdmin: da_admin credentials are in /usr/local/directadmin/conf/mysql.conf
. /usr/local/directadmin/conf/mysql.conf
for db in $(mysql -u"$user" -p"$passwd" -N -e 'SHOW DATABASES' | grep -Ev '^(information_schema|performance_schema|sys)$'); do
  mysqldump -u"$user" -p"$passwd" --single-transaction --quick --routines --events --triggers "$db" \
    | gzip -c > "$DUMPDIR/current/$db.sql.gz" || { echo "dump $db FAILED"; FAIL=1; }
done
restic -r $MNT/restic/_mysql backup --tag mysql "$DUMPDIR/current" || FAIL=1
restic -r $MNT/restic/_mysql forget --prune $KEEP || FAIL=1

# 2) Per user: /home/<user>
for d in /home/*/; do
  u=$(basename "$d")
  [ "$u" = "tmp" ] && continue
  repo=$MNT/restic/$u
  [ -d "$repo" ] || restic init --repo "$repo"
  restic -r "$repo" backup "$d" --tag "$u" --one-file-system \
    --exclude-caches --exclude-file /root/restic/excludes.txt \
    || FAIL=1   # exit 3 = some files unreadable; also counted as a failure
  restic -r "$repo" forget --prune $KEEP || FAIL=1
done

# 3) Weekly (Sunday) repository integrity check
if [ "$(date +%u)" = 7 ]; then
  for r in $MNT/restic/*/; do restic -r "$r" check --read-data-subset=5% || FAIL=1; done
fi

echo "===== $(date) done, fail=$FAIL ====="
exit $FAIL
