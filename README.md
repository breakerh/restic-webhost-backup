# restic-directadmin-backup

Per-user [restic](https://restic.net) backups for a DirectAdmin server, plus MySQL/MariaDB dumps,
a retention policy and an interactive restore menu.

- One restic repository **per user** (`/home/<user>`), so a restore never touches other users.
- One repository for **database dumps** (one gzip file per database, kept in a separate folder).
- Retention: **7 daily, 4 weekly, 6 monthly, 1 yearly** per repository.
- Cache, log and trash folders are excluded (WordPress caches such as WP Rocket, Elementor/Divi,
  LiteSpeed, W3TC; backup plugins; `*.log`; Maildir trash; `node_modules`, ...).
- `restic-setup.sh` finds a spare disk, lets you choose it, formats it (only if empty and only after
  confirmation), mounts it, and installs everything.
- `restic-restore` is a whiptail menu to browse snapshots and restore files, folders or whole
  databases.

## Contents

| File | Purpose |
|---|---|
| `restic-setup.sh` | One-time interactive setup (disk, mount, packages, repos, scripts, cron) |
| `restic-backup.sh` | Nightly job: dumps, per-user backups, `forget --prune`, weekly integrity check |
| `restic-restore` | Interactive restore menu (run `restic-restore`) |
| `restic-excludes.txt` | Exclude patterns used for the user backups |

## Requirements

- DirectAdmin server, run as `root`
- Debian/Ubuntu (`apt`) or RHEL-like (`dnf`, uses EPEL) - setup installs `restic`, `jq`, `whiptail`
- A separate disk or mounted storage for the repositories (see the note on offsite copies below)
- DirectAdmin's `/usr/local/directadmin/conf/mysql.conf` (used for the database dumps)

## Install

```bash
git clone https://github.com/breakerh/restic-directadmin-backup.git
cd restic-directadmin-backup
./restic-setup.sh            # optional: -m /other/mountpoint (default /backup)
```

The setup:

1. scans for unused disks/partitions and shows a menu (or tells you to attach a disk first);
2. formats an **empty** disk as ext4 after you type the device path to confirm, or uses an existing
   ext2/3/4 or xfs filesystem as is (it shows what is on it first). Nothing is touched without asking;
3. mounts it, adds a `nofail` UUID entry to `/etc/fstab` (the old file is backed up) and grows the
   filesystem if the disk was enlarged;
4. installs the packages, creates `/root/restic/password` and `/root/restic/config`;
5. creates the repositories and installs the scripts;
6. optionally installs `/etc/cron.d/restic-backup` (daily 02:30).

**Save `/root/restic/password` somewhere else as well** (password manager). Without it no restore is
possible.

## What lives where

| Path | Content |
|---|---|
| `/backup/restic/<user>` | restic repository per user |
| `/backup/restic/_mysql` | restic repository holding the database dumps |
| `/backup/mysql-dumps/current` | latest dump files (`<database>.sql.gz`) |
| `/root/restic/password` | repository password (0600) |
| `/root/restic/config` | mountpoint (`MNT=...`) read by the backup and restore scripts |
| `/root/restic/excludes.txt` | exclude patterns |
| `/usr/local/sbin/restic-backup.sh` | nightly job |
| `/usr/local/sbin/restic-restore` | restore menu |
| `/var/log/restic-backup.log` | log of the nightly job |

## Retention

Set in `restic-backup.sh`:

```
KEEP="--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 1"
```

Applied per repository with `restic forget --prune`. On Sundays 5% of the data of every repository is
read back and verified (`restic check --read-data-subset=5%`).

## Excludes

Edit `/root/restic/excludes.txt`; patterns without a leading `/` match at any depth. The mail
(`imap/`) is **included**; only Trash/Junk folders are skipped.

## Restore

```bash
restic-restore
```

1. choose a repo (a user, or `_mysql`)
2. choose a snapshot
3. browse and select a file or folder, then restore it to its **original location** (with an optional
   dry run first) or to **another target root** (default `<mountpoint>/restore`)
4. for a `*.sql.gz` dump there is a third option: import it straight into MariaDB/MySQL (the database
   must already exist; existing tables are replaced because the dump contains `DROP TABLE`).
   You can use the DirectAdmin admin credentials or enter your own.

Plain restic works too:

```bash
export RESTIC_PASSWORD_FILE=/root/restic/password
restic -r /backup/restic/<user> snapshots
restic -r /backup/restic/<user> restore latest --target /tmp/restore --include /home/<user>/domains
```

## Monitoring

- Check `/var/log/restic-backup.log` for `fail=0` after each run (`fail=1` = at least one step failed).
- Disk usage: `df -h /backup` and `du -sh /backup/restic/* | sort -h | tail`.

## Important notes

- If the backup disk is attached to the same host/hypervisor as the data it protects, it is **not
  an offsite backup**. Consider copying the repositories elsewhere, e.g.
  `restic copy` to S3 / Backblaze B2 / another server.
- Test a restore after setup (use "another target root" first).
- A database dump is made with `--single-transaction`, which is consistent for InnoDB; MyISAM tables
  are not locked consistently.
- The scripts use `/home/*` as the list of users and skip `tmp` and `lost+found`.

## License

MIT
