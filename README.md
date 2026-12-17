# restic-directadmin-backup

Per-site [restic](https://restic.net) backups for web servers - DirectAdmin out of the box, but also
plain Apache / nginx servers - plus database dumps, a retention policy and an interactive restore menu.

- One restic repository **per site/user**, so a restore never touches anything else.
- One repository for the **database dumps** (one gzip file per database, in a separate folder).
- Retention (default): **7 daily, 4 weekly, 6 monthly, 1 yearly** per repository, changeable during setup.
- Cache, log and trash folders are excluded (WordPress caches such as WP Rocket, Elementor/Divi,
  LiteSpeed, W3TC; backup plugins; `*.log`; Maildir trash; `node_modules`, ...).
- `restic-setup.sh` is a whiptail menu tool (same look as `restic-restore`): it finds a spare disk, lets you
  choose it, formats it (only if empty and only after confirmation), mounts it, installs restic if needed and asks how
  to find the sites and databases. No disk? You can pick or create a folder instead (works, but not advised) or use S3-compatible storage.
- `restic-restore` is a whiptail menu to browse snapshots and restore files, folders or whole databases.

## Contents

| File | Purpose |
|---|---|
| `restic-setup.sh` | One-time interactive setup (disk, packages, sites, databases, repos, scripts, cron). Safe to rerun |
| `restic-backup.sh` | Nightly job: dumps, per-site backups, `forget --prune`, weekly integrity check |
| `restic-restore` | Interactive restore menu (run `restic-restore`) |
| `restic-excludes.txt` | Exclude patterns used for the site backups |

## Requirements

- Linux, run as `root`. Debian/Ubuntu (`apt`) and RHEL-like (`dnf`, uses EPEL) are handled for you.
- A separate disk or mounted storage for the repositories (see the note on offsite copies below).
- MariaDB/MySQL client tools (`mysql`/`mariadb` and `mysqldump`/`mariadb-dump`) if you want database dumps.
- `restic`, `jq`, `whiptail` and `openssl` are installed by the setup when missing. If your distribution has
  no restic package, the official release binary is downloaded from GitHub and its SHA-256 checksum is verified.

## Install

```bash
git clone https://github.com/breakerh/restic-directadmin-backup.git
cd restic-directadmin-backup
./restic-setup.sh            # optional: -m /other/mountpoint (default /backup)
```

The setup walks through:

1. **Backup disk.** It scans for unused disks and partitions and shows a menu: empty disks (formatted as
   ext4 only after you type the device path), disks that already hold an ext2/3/4 or xfs filesystem (it
   shows what is on it first and uses it as is), or an existing mounted path. Disks that are in use are
   never offered. If nothing suitable exists it tells you to attach a disk and scans again. It mounts the
   disk, adds a `nofail` UUID line to `/etc/fstab` (the old file is backed up) and grows the filesystem if
   the disk was enlarged.
   **A folder instead of a disk** is always available as a menu item. You can pick an existing folder or have it
   created, but this is **not advised**: backups on the same disk are lost together with the data. The setup warns
   and asks for confirmation; such a folder is recorded with `REQUIRE_MOUNT=0`. Sites that overlap the backup
   folder are skipped automatically.
   **S3-compatible storage** (AWS, Hetzner, Wasabi, Backblaze B2, MinIO, ...) is a menu item too, either as the
   only target (nothing stored locally except a staging folder for the database dumps) or - offered after you have
   chosen a disk or folder - as an **offsite copy**: after every backup run the snapshots are copied to the bucket
   with `restic copy` (destination repositories are created with `--copy-chunker-params`, so deduplication works).
   The setup asks for endpoint, bucket, prefix (default: the hostname), region (optional) and keys, and tests the
   login. The keys are stored in `/root/restic/s3.env` (0600); the repository password is the same for local and S3.
2. **Packages**, including restic (see above).
3. **What to back up** (sites):
   - **DirectAdmin** (detected automatically): every user in `/home`.
   - **Scan Apache/nginx**: reads the vhost / `server {}` configuration for document roots. A docroot such as
     `/home/www/shop/public_html` is widened to its parent (`/home/www/shop`) so code outside the docroot is
     included; default placeholder pages are commented out; nested paths are merged. You review and can edit
     the result before it is accepted.
   - **Base folder**: you give e.g. `/home/www`; every subfolder is a site, and new subfolders are picked up
     automatically.
   - **Manual**: you enter the locations (and repository names) yourself.
4. **Databases**:
   - **DirectAdmin admin** (`da_admin` from `mysql.conf`) on DirectAdmin servers.
   - **One admin account that sees every database** (recommended): the local root login over the unix
     socket if that works, otherwise a user/password that is tested and stored in `/root/restic/db.cnf` (0600).
   - **Credentials per database** (not advised): stored in plain text in `/root/restic/db-users.conf` (0600);
     new databases are not picked up automatically and users without all privileges give incomplete dumps.
   - **None**: no dumps.
5. **Retention**, then the repository password, scripts, repositories, and (optionally) the nightly cron job.

**Save `/root/restic/password` somewhere else as well** (password manager). Without it no restore is possible.

## Configuration

`/root/restic/config` is a shell file written by the setup (rerun the setup, or edit it by hand):

```bash
MNT=/backup                      # where the backup disk is mounted (or the folder)
REQUIRE_MOUNT=1                  # 1 = MNT must be a mountpoint (default), 0 = plain folder (not advised)
S3_MODE=none                     # none | copy (local + offsite copy) | only (S3 is the only target)
S3_BASE=s3:https://s3.example.com/bucket/myserver   # one repository per site below this
S3_KEEP=                         # retention on S3 (default: same as KEEP)
SITES_MODE=directadmin           # directadmin | basedir | list
SITES_BASE=/home/www             # basedir mode only
DB_MODE=socket                   # directadmin | admin | socket | peruser | none
KEEP='--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 1'
```

`list` mode reads `/root/restic/sites.conf`:

```
# name|path - one restic repository per line, # = ignored
shop.example.com|/home/www/shop
blog.example.com|/var/www/blog
mail|/var/vmail
```

Names may only contain letters, digits, `.`, `_`, `-`. Handy to add paths outside the web root (mail, configs).
Preview what will be backed up with `restic-backup.sh --list-sites`.

## What lives where

| Path | Content |
|---|---|
| `/backup/restic/<name>` | restic repository per site/user |
| `/backup/restic/_mysql` | restic repository holding the database dumps |
| `/backup/mysql-dumps/current` | latest dump files (`<database>.sql.gz`) |
| `/root/restic/password` | repository password (0600) |
| `/root/restic/config` | settings above |
| `/root/restic/sites.conf`, `db.cnf`, `db-users.conf` | site list / DB credentials, depending on the modes |
| `/root/restic/s3.env` | S3 access keys (0600), only when S3 is used |
| `/root/restic/excludes.txt` | exclude patterns |
| `/usr/local/sbin/restic-backup.sh` | nightly job |
| `/usr/local/sbin/restic-restore` | restore menu |
| `/var/log/restic-backup.log` | log of the nightly job |

## Excludes

Edit `/root/restic/excludes.txt`; patterns without a leading `/` match at any depth. Mail folders are
**included**; only Trash/Junk folders are skipped.

## Restore

```bash
restic-restore
```

0. with an offsite copy configured: choose to restore from the local repositories or from S3
1. choose a repo (a site/user, or `_mysql`)
2. choose a snapshot (the menu starts in the folder that was backed up)
3. browse and select a file or folder, then restore it to its **original location** (with an optional dry
   run first) or to **another target root** (default `<mountpoint>/restore`)
4. for a `*.sql.gz` dump there is a third option: import it straight into MariaDB/MySQL. The database must
   already exist; existing tables are replaced because the dump contains `DROP TABLE`. It offers the same
   credentials the backup uses (DirectAdmin admin, stored admin account or root socket) or asks for others.

Plain restic works too:

```bash
export RESTIC_PASSWORD_FILE=/root/restic/password
restic -r /backup/restic/<name> snapshots
restic -r /backup/restic/<name> restore latest --target /tmp/restore --include /path/inside/snapshot
```

## Monitoring

- Check `/var/log/restic-backup.log` for `fail=0` after each run (`fail=1` = at least one step failed).
- Disk usage: `df -h /backup` and `du -sh /backup/restic/* | sort -h | tail`.
- On Sundays 5% of the data of every repository is read back and verified.

## Important notes

- If the backup disk is attached to the same host/hypervisor as the data it protects, it is **not an
  offsite backup**: choose the S3 offsite copy in the setup (or copy the repositories elsewhere yourself).
- Test a restore after setup (use "another target root" first).
- With S3, make sure the bucket exists and the keys may list, read, write and delete objects (prune deletes).
  On S3 the weekly check only verifies metadata (reading all data would cost bandwidth). `restic copy`
  uploads the whole snapshot on the first run, so the first nightly run can take long.
- Dumps use `--single-transaction` (consistent for InnoDB; MyISAM tables are not locked consistently).
- cron runs with a minimal `PATH`; the backup script adds `/usr/local/bin` and friends itself.
- Database passwords are never put on a command line; temporary option files are 0600 and removed.
- Only MySQL/MariaDB is supported for dumps (no PostgreSQL yet).

## License

MIT
