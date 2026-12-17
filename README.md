<div align="center">

# 🗄️ restic-webhost-backup

**Per-site [restic](https://restic.net) backups for web servers** — DirectAdmin out of the box,
but just as happy on plain Apache / nginx. Database dumps, retention, offsite copy to S3
and an interactive restore menu included.

![Shell](https://img.shields.io/badge/shell-bash-4EAA25?logo=gnubash&logoColor=white)
![restic](https://img.shields.io/badge/backup-restic-2F6DB5)
![DirectAdmin](https://img.shields.io/badge/DirectAdmin-supported-1B6AC9)
![Apache / nginx](https://img.shields.io/badge/Apache%20%2F%20nginx-supported-brightgreen)
![S3](https://img.shields.io/badge/S3--compatible-offsite-orange)
![License](https://img.shields.io/badge/license-PolyForm%20Noncommercial-blueviolet)
![Commercial](https://img.shields.io/badge/commercial%20use-license%20required-critical)

</div>

---

## ✨ Features

| | |
|---|---|
| 🧩 **One repository per site/user** | A restore never touches anything else. |
| 🗃️ **Database dumps** | One gzip file per database, kept in their own repository. |
| ♻️ **Retention** | Default `7 daily · 4 weekly · 6 monthly · 1 yearly`, changeable in the setup. |
| 🧹 **Smart excludes** | WordPress caches (WP Rocket, Elementor/Divi, LiteSpeed, W3TC, …), backup plugins, `*.log`, Maildir trash, `node_modules`. |
| 💽 **Disk wizard** | Finds a spare disk, formats it *only if empty and only after confirmation*, mounts it, adds it to `fstab`. |
| ☁️ **S3-compatible storage** | AWS, Hetzner, Wasabi, Backblaze B2, MinIO, … as the only target or as an **offsite copy**. |
| 🔍 **Site discovery** | DirectAdmin users, Apache/nginx vhosts, a base folder (`/home/www/*`) or manual locations. |
| 🖥️ **Restore menu** | whiptail TUI: browse snapshots, restore files/folders, import a database dump straight into MariaDB/MySQL. |

## 📸 Screenshots

<p align="center">
  <img src="docs/img/setup-welcome.webp" alt="restic-setup welcome screen" width="49%">
  <img src="docs/img/restore-menu.webp" alt="restic-restore: choose a repository" width="49%">
</p>
<p align="center"><sub>Left: the setup wizard · Right: the restore menu (<code>restic-restore</code>)</sub></p>

## 🗺️ How it works

```mermaid
flowchart LR
    subgraph Server
        S1["/home/user1"] --> R1[("restic repo<br/>user1")]
        S2["/home/user2"] --> R2[("restic repo<br/>user2")]
        DB[("MariaDB / MySQL")] -->|"dump per database"| D["mysql-dumps/current"] --> R3[("restic repo<br/>_mysql")]
    end
    R1 & R2 & R3 -->|"restic copy<br/>(optional)"| S3[("S3 bucket<br/>offsite")]
    subgraph Disk["Backup disk / folder"]
        R1
        R2
        R3
    end
```

Every night at 02:30 (cron) `restic-backup.sh` dumps the databases, backs up every site into its own
repository, applies the retention policy and — if configured — copies the new snapshots to S3.

## 📦 What's inside

| File | Purpose |
|---|---|
| [`restic-setup.sh`](restic-setup.sh) | One-time interactive setup (disk, packages, sites, databases, S3, repos, scripts, cron). Safe to rerun. |
| [`restic-backup.sh`](restic-backup.sh) | The nightly job: dumps, per-site backups, `forget --prune`, offsite copy, weekly integrity check. |
| [`restic-restore`](restic-restore) | Interactive restore menu — just run `restic-restore`. |
| [`restic-excludes.txt`](restic-excludes.txt) | Exclude patterns for the site backups. |

## 🚀 Quick start

```bash
git clone https://github.com/breakerh/restic-webhost-backup.git
cd restic-webhost-backup
sudo ./restic-setup.sh          # optional: -m /other/mountpoint (default /backup)
```

**Requirements:** Linux and `root`. Debian/Ubuntu (`apt`) and RHEL-like (`dnf`, via EPEL) are handled.
`restic`, `jq`, `whiptail` and `openssl` are installed when missing; without a restic package the official
release binary is downloaded and its SHA-256 checksum verified. For database dumps you need the
MariaDB/MySQL client tools.

> [!IMPORTANT]
> **Save `/root/restic/password` somewhere else as well** (password manager). Without it no restore is possible.

## 🧙 The setup wizard

The setup is a whiptail menu tool (same look as `restic-restore`). Nothing is formatted, mounted or
scheduled without asking, and a log is written to `/var/log/restic-setup.log`.

<details>
<summary><b>1 · Backup target</b> — disk, folder or S3</summary>

- **Disk or partition.** Unused disks are scanned and listed: empty ones (formatted as ext4 *only after you type
  the device path*), ones with an existing ext2/3/4/xfs filesystem (shown first, used as is). Disks that are in
  use are never offered. It mounts the disk, adds a `nofail` UUID line to `/etc/fstab` (old file backed up) and
  grows the filesystem if the disk was enlarged. No disk? It tells you how to attach one and scans again.
- **A folder** is always available, but **not advised**: backups on the same disk are lost together with the data.
  The setup warns and asks for confirmation (`REQUIRE_MOUNT=0`). Sites that overlap the backup folder are skipped.
- **S3-compatible storage** — either as the only target (only a staging folder for the dumps stays local) or,
  offered after you chose a disk/folder, as an **offsite copy**. Asks for endpoint, bucket, prefix (default: the
  hostname), region (optional) and keys, then tests the login. Keys go to `/root/restic/s3.env` (0600).

</details>

<details>
<summary><b>2 · What to back up</b> — sites</summary>

| Mode | How |
|---|---|
| **DirectAdmin** *(auto-detected)* | every user in `/home` becomes a repository |
| **Scan Apache / nginx** | vhosts and `server {}` blocks are parsed for document roots (a docroot like `…/public_html` is widened to its parent; default placeholder pages are unticked). You get a **checklist** to tick/untick, and can add or edit locations |
| **Base folder** | e.g. `/home/www` — every subfolder is a site, new subfolders are picked up automatically |
| **Manual** | enter locations and repository names yourself |

</details>

<details>
<summary><b>3 · Databases</b></summary>

| Mode | Description |
|---|---|
| **DirectAdmin admin** | `da_admin` from DirectAdmin's `mysql.conf` |
| **One admin account** *(recommended)* | local root via the unix socket if that works, otherwise user/password (tested, stored in `/root/restic/db.cnf`, 0600) |
| **Per database** *(not advised)* | credentials per database in `/root/restic/db-users.conf` (0600). New databases are not picked up automatically and users without all privileges give incomplete dumps |
| **None** | no dumps |

Passwords never appear on a command line: temporary 0600 option files are used and removed afterwards.

</details>

<details>
<summary><b>4 · Retention, password, cron</b></summary>

Retention is asked (defaults above), a random repository password is created in `/root/restic/password`, the
repositories are initialised and — if you agree — `/etc/cron.d/restic-backup` is installed (daily 02:30).

</details>

## ⚙️ Configuration

`/root/restic/config` is a shell file written by the setup (rerun the setup, or edit it by hand):

```bash
MNT=/backup                      # backup disk mountpoint (or folder)
REQUIRE_MOUNT=1                  # 1 = MNT must be a mountpoint, 0 = plain folder (not advised)
SITES_MODE=directadmin           # directadmin | basedir | list
SITES_BASE=/home/www             # basedir mode only
DB_MODE=socket                   # directadmin | admin | socket | peruser | none
S3_MODE=none                     # none | copy (local + offsite copy) | only (S3 is the only target)
S3_BASE=s3:https://s3.example.com/bucket/myserver   # one repository per site below this
S3_KEEP=                         # retention on S3 (default: same as KEEP)
KEEP='--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 1'
```

`list` mode reads `/root/restic/sites.conf`:

```text
# name|path - one restic repository per line, # = ignored
shop.example.com|/home/www/shop
blog.example.com|/var/www/blog
mail|/var/vmail
```

Names may contain letters, digits, `.`, `_`, `-`. Handy for paths outside the web root (mail, configs).
Preview what will be backed up: `restic-backup.sh --list-sites`.

### 📁 What lives where

| Path | Content |
|---|---|
| `/backup/restic/<name>` | restic repository per site/user |
| `/backup/restic/_mysql` | repository holding the database dumps |
| `/backup/mysql-dumps/current` | latest dump files (`<database>.sql.gz`) |
| `/root/restic/password` | repository password (0600) |
| `/root/restic/config` | the settings above |
| `/root/restic/sites.conf` · `db.cnf` · `db-users.conf` · `s3.env` | site list / credentials, depending on your choices |
| `/root/restic/excludes.txt` | exclude patterns (patterns without a leading `/` match at any depth) |
| `/usr/local/sbin/restic-backup.sh` · `restic-restore` | the installed scripts |
| `/var/log/restic-backup.log` | log of the nightly job |

Mail folders are **included** in the backups; only Trash/Junk folders are skipped.

## 🔄 Restore

```bash
restic-restore
```

1. *(with an offsite copy)* choose to restore from the **local** repositories or from **S3**
2. choose a repository — a site/user, or `_mysql` for the database dumps
3. choose a snapshot; the browser starts in the folder that was backed up
4. select a file or folder and restore it to its **original location** (optional dry run first) or to
   **another target root** (default `<mountpoint>/restore`)
5. for a `*.sql.gz` dump there is a third option: **import it straight into MariaDB/MySQL**. The database must
   already exist; existing tables are replaced (the dump contains `DROP TABLE`). It offers the credentials the
   backup uses, or asks for others.

Plain restic works as well:

```bash
export RESTIC_PASSWORD_FILE=/root/restic/password
restic -r /backup/restic/<name> snapshots
restic -r /backup/restic/<name> restore latest --target /tmp/restore --include /path/inside/snapshot
```

## 📈 Monitoring

- `grep 'fail=' /var/log/restic-backup.log | tail` — `fail=0` is good, `fail=1` means at least one step failed.
- Disk usage: `df -h /backup` and `du -sh /backup/restic/* | sort -h | tail`.
- Every Sunday 5% of the data of each local repository is read back and verified (on S3 only metadata).

## ⚠️ Good to know

- **A disk on the same host/hypervisor is not an offsite backup.** Use the S3 offsite copy in the setup.
- With S3: the bucket must exist and the keys need list, read, write **and delete** permissions (prune deletes).
  The first `restic copy` uploads everything, so the first nightly run can take a long time.
- **Test a restore** after setup — use "another target root" first.
- Dumps use `--single-transaction`: consistent for InnoDB, MyISAM tables are not locked consistently.
- cron runs with a minimal `PATH`; the backup script adds `/usr/local/bin` and friends itself.
- Only MySQL/MariaDB is supported for dumps (no PostgreSQL yet).

## 📄 License

Free for **noncommercial** use under the [PolyForm Noncommercial License 1.0.0](LICENSE) — your own servers,
hobby and personal projects, learning, research, charities and education.

**Freelancers (zzp), agencies, hosting providers and companies need a commercial license** — see
[COMMERCIAL.md](COMMERCIAL.md). It includes updates and email support with a first response within 24 hours on
business days. Questions or a quote: **bhammer93@gmail.com**.

Copyright (c) 2026 breakerh. This is not open source in the OSI sense: commercial use is not permitted without a license.
