# luci-app-restic

A LuCI web interface for [restic](https://restic.net/) on OpenWrt: repository status,
snapshot browsing, scheduled backups and integrity checks, all driven from UCI.

OpenWrt packages `restic` but ships no LuCI front end for it. This fills that gap.

Tested on OpenWrt 25.12.6 with restic 0.17.3 (x86-64 in a VM — full backup, wipe,
reflash, restore, a plain sysupgrade, a real `owut upgrade --remove luci-app-restic,restic`,
two upgrades in a row with the feed unreachable on first boot, and uninstall; each upgrade
was followed by automatic reinstall, a scheduled backup and a byte-for-byte restore — and
mediatek/filogic aarch64).

## Why this exists

OpenWrt's own **System → Backup / Flash Firmware** page produces a config tarball on demand
and hands it to your browser. That is useful and it is not a backup: it is manual, it keeps
no history, it stays on whatever laptop you downloaded it to, and nothing tells you when it
last happened. The moment you want *scheduled, off-site, verifiable* backups of a router,
you are on the command line.

`rclone` is the usual answer and it is the wrong one. `rclone sync` is a mirror: corrupt or
delete a file on the router and the next run destroys the good copy at the far end. restic
takes snapshots — every one a complete restorable image, only changed data uploaded, and an
earlier snapshot can never be damaged by a later run. That difference is the whole reason
this app wraps restic and not something simpler.

## What it does — the LuCI pages

All three pages live under **Services → Restic Backup**. The web UI never invokes restic
directly: it calls `/usr/sbin/restic-job`, the same program cron calls, and reads the JSON
state files that program writes.

- **Overview** — one row per configured backup job plus the integrity check, read from the
  last-run state files (so it still renders when the backend is unreachable): status
  (OK / FAILED / running / never run), last run time, how long it took, the last message
  (including any warning, e.g. that the password file is not mode 0600), the schedule, a
  **Run now** button per job and a **Log** button that shows the tail of that job's log with
  its line breaks intact. Below the table, **Repository maintenance**: **Remove stale locks**
  (restic unlocks the repository; do this only when no run is active) and **Create the
  repository** → **Initialise repository** (the only control that runs `restic init`; a
  backup or check never creates a repository on its own). At the bottom, a version line
  such as `luci-app-restic 1.4.0 · restic 0.17.3 compiled with go1.26.12 on linux/arm64`:
  the first part is read from the installed package at run time (apk), the second is
  `restic version`.
- **Snapshots** — the list restic itself reports, newest first, with time, short ID, host,
  tags, paths and size. "The repository is reachable and contains no snapshots" and "Could
  not read the repository" are different screens on purpose: an unreachable backend is never
  shown as an empty list. Restores are done from the shell (see **Disaster recovery**).
- **Settings** — the Repository section (Enabled, Repository, Password file, Credentials
  file, Cache directory, Notify command), the Backup jobs grid (Enabled, Paths, Excludes,
  Skip cache directories, Pre-backup command, Tag, Schedule, Keep last / daily / weekly /
  monthly / yearly), and the Integrity check section (Enabled, Verify data — e.g. `5%` — and
  Schedule). **Save & Apply** writes `/etc/config/restic`, rewrites the scheduler's crontab
  and starts or stops the scheduler according to Enabled.

Backends are whatever your restic build supports: S3 and S3-compatible (Cloudflare R2,
Backblaze B2, MinIO, Wasabi), SFTP, REST server, or a local path such as a USB disk.

## Install from the signed feed

From 1.4.0 the package is published through a small signed apk feed on the project's GitHub
Pages: `https://farmall856.github.io/luci-app-restic/packages.adb`. The index and the packages
are signed with the project's stable key; its public half is
`https://farmall856.github.io/luci-app-restic/luci-app-restic.pem` with SHA-256
`16c119fa520b5b9b20863bf43963bb4e0aa57c191021a7981b322d6cd38c4dbc`.

The feed and its key are deliberately **not** installed globally:

- The feed URL is in the package file `/usr/share/luci-app-restic/feed`, **not** in
  `/etc/apk/repositories.d/`. apk reads only the repositories there, and `owut` sends every
  file there to the ASU server, which rejects custom repositories. Every command that uses
  the feed passes `--repository <url>` explicitly.
- The key lives only in the private keys directory `/etc/restic/apk-keys/`, not in
  `/etc/apk/keys/`, so it is not trusted for any other apk operation. Because apk's
  `--keys-dir` replaces the system keys directories rather than adding to them, that
  directory also holds copies of OpenWrt's official keys from `/etc/apk/keys/`, so the
  official feeds still verify on the same command. Every command that uses the feed passes
  `--keys-dir /etc/restic/apk-keys`.

On the router, as root, for the first install from the feed (or install the release `.apk`
once, below, which ships the feed file and key and copies the official keys at install):

```sh
# Set up the private keys dir: our public key plus copies of the official keys
mkdir -p /etc/restic/apk-keys
wget -O /etc/restic/apk-keys/luci-app-restic.pem \
  https://farmall856.github.io/luci-app-restic/luci-app-restic.pem
cp /etc/apk/keys/*.pem /etc/restic/apk-keys/

sha256sum /etc/restic/apk-keys/luci-app-restic.pem   # must match the SHA-256 above
apk add --repository https://farmall856.github.io/luci-app-restic/packages.adb \
  --keys-dir /etc/restic/apk-keys restic jsonfilter luci-app-restic
```

Check the key before trusting it: `sha256sum /etc/restic/apk-keys/luci-app-restic.pem` must
print `16c119fa520b5b9b20863bf43963bb4e0aa57c191021a7981b322d6cd38c4dbc`; the same public key
is in the repository at `root/etc/restic/apk-keys/luci-app-restic.pem`. The command above
needs no `--allow-untrusted`. Without `--keys-dir` the same `apk add --repository ...` fails
with `UNTRUSTED signature`, because the key is not in `/etc/apk/keys/`.

## Install from a release

Supported: OpenWrt 25.12 (apk). The release package is `arch:noarch` — one file installs on
every target. It needs `luci-base` (already on any LuCI install), `restic` and `jsonfilter`
from the OpenWrt feeds. Release packages are signed with the project key (see **Package
signing**); without the private keys directory, install with `--allow-untrusted` after
checking the SHA-256. Installing the release package once also creates the feed URL file, the
private keys directory (with the public key) and its copies of the official keys, and adds the
keep lines to `/etc/sysupgrade.conf`; later updates can use the signed feed command below.

**restic 0.17 or newer is required** (OpenWrt 25.12 ships restic 0.17.3-r2). The runner tells
a missing repository from a wrong password by restic's exit codes (10 = repository does not
exist, 12 = wrong password), which restic gained in 0.17. OpenWrt 24.10 ships restic 0.16.4,
where both are exit 1; on 24.10 `restic-job init` therefore fails with "cannot open
repository (restic exit 1)" and no repository is created, so 24.10 is not supported by this
release.

On the router, as root:

```sh
# Download luci-app-restic-1.4.0-r1.apk and SHA256SUMS from the GitHub Releases page
# (https://github.com/farmall856/luci-app-restic/releases/tag/v1.4.0) to /tmp, then:
sha256sum /tmp/luci-app-restic-1.4.0-r1.apk
grep 'luci-app-restic-1.4.0-r1.apk' /tmp/SHA256SUMS     # the two hashes must match

apk update
apk add restic jsonfilter
# with the private keys dir present (Install from the signed feed):
apk add --keys-dir /etc/restic/apk-keys /tmp/luci-app-restic-1.4.0-r1.apk
# or, without the key on the router yet:
apk add --allow-untrusted /tmp/luci-app-restic-1.4.0-r1.apk
```

Then open **Services → Restic Backup**, set the repository and credentials as in
**Configuration** below (or the worked R2 example). The package ships with
`globals.enabled` at `0`, so nothing is scheduled until you turn Enabled on and apply, or
run:

```sh
/etc/init.d/restic-backup enable
/etc/init.d/restic-backup reload
```

### Upgrading in place

Install the new release over the installed one:

From the signed feed (this is the command shown on the Overview page):

```sh
luci-app-restic-feed update
```

That helper refreshes the copies of OpenWrt's official keys in `/etc/restic/apk-keys/`
(deleting any retired key except ours), then runs `apk --keys-dir /etc/restic/apk-keys
--repository <url from /usr/share/luci-app-restic/feed> add -u luci-app-restic restic`.

Or from a release file:

```sh
sha256sum /tmp/luci-app-restic-1.4.0-r1.apk     # compare with SHA256SUMS
apk add --keys-dir /etc/restic/apk-keys /tmp/luci-app-restic-1.4.0-r1.apk
# or, without the private keys dir:
apk add --allow-untrusted /tmp/luci-app-restic-1.4.0-r1.apk
```

- `/etc/config/restic` is a package conffile and is **kept**: repository, jobs, schedules and
  retention are not touched. Credentials, state files and the crontab under `/etc/restic`
  are not package files and are untouched.
- If a release changes the packaged default config, apk leaves the new default beside yours
  as `/etc/config/restic.apk-new`. Your working `/etc/config/restic` stays in force; review
  the `.apk-new` and merge anything you want (never move it over the live file blindly).
- The scheduler keeps running. Reload the LuCI page in the browser (the static JS is
  cached); the version line at the bottom of the Overview confirms the new version, or run
  `apk info -e -v luci-app-restic`.

### Package signing

From 1.4.0 the release package and the feed index are signed with the project's stable apk v3
signing key (ECDSA P-256). Only the public half is published: it is served next to the feed
index, shipped in the package as `/etc/restic/apk-keys/luci-app-restic.pem`, and kept in the
repository at `root/etc/restic/apk-keys/luci-app-restic.pem`, SHA-256
`16c119fa520b5b9b20863bf43963bb4e0aa57c191021a7981b322d6cd38c4dbc`. The private keys
directory also holds copies of OpenWrt's official keys, because `apk --keys-dir` replaces the
system keys directories; the key is not placed in `/etc/apk/keys/`. The private key is kept
off the repository and signs packages and the feed index at release time
(`scripts/build-feed.sh`). Releases up to 1.3.3 were unsigned and needed
`apk add --allow-untrusted` plus a SHA256SUMS check.

Note that `UNTRUSTED signature` from apk has two different causes and the message does not
distinguish them: a package signed by a key the command does not trust (fixed by passing
`--keys-dir /etc/restic/apk-keys` or using `--allow-untrusted`), and a file that is not a
package at all (see below).

### Do not feed the source tarball to apk

A source archive from GitHub's "Download ZIP" / source tarball handed to `apk add` or
LuCI's **Upload Package…** button fails with:

```
ERROR: /tmp/luci-app-restic.tar.gz: UNTRUSTED signature
```

That reads like a signing-key problem and actually means *this is not a package* — no
`.PKGINFO`, no signature section. `--allow-untrusted` does not help, because there is no
package metadata to trust. Use the `.apk` from the Releases page.

## Build the package from source

```sh
git clone https://github.com/farmall856/luci-app-restic.git
cd luci-app-restic
./build.sh                                   # defaults to 25.12.6, mediatek/filogic; result in dist/
RELEASE=25.12.6 TARGET=ath79/generic ./build.sh
```

`build.sh` fetches the official OpenWrt SDK for that release and target, **verifies its
sha256 against the published `sha256sums` before unpacking** — it is a toolchain that will
execute on your machine — installs the luci feed, and leaves the package in `dist/`. Copy it
to the router and install it with `apk add --allow-untrusted ./luci-app-restic-*.apk`,
together with `restic` and `jsonfilter`.

Host build dependencies: `zstd wget make gcc python3 git rsync unzip file`. `wget`
specifically must be **GNU** wget — the SDK tests `wget --version | grep GNU`, so curl does
not substitute, and `FORCE=1` does not override that check.

### Trying it without the SDK

```sh
./install.sh --dry-run     # show what would be written
./install.sh
./uninstall.sh             # add --purge to remove /etc/config/restic and the state files too
```

`install.sh` copies the files into place after validating every JSON file with the router's
own `jsonfilter` and every script with `sh -n`, then reloads rpcd and verifies `luci.restic`
is actually on ubus before declaring success. That last check matters: a malformed rpcd ACL
does not break this page, it breaks **rpcd**, and broken rpcd breaks all of LuCI including
the page you would use to fix it.

**This is a development convenience, not a release.** `apk` does not know the files exist,
so `apk upgrade` will not touch them, and a sysupgrade removes everything outside `/etc`
unless listed in `/etc/sysupgrade.conf`. Install the release package for anything you
intend to keep.

## Configuration

Everything lives in `/etc/config/restic`, and the web UI writes the same file. A minimal
setup is a repository, a password file, and one job:

```
config restic 'globals'
	option enabled '1'
	option repository 's3:https://ACCOUNT_ID.r2.cloudflarestorage.com/my-bucket'
	option password_file '/etc/restic/password'
	option env_file '/etc/restic/env'
	option cache_dir '/mnt/usb/restic-cache'

config job 'system'
	option enabled '1'
	list path '/etc'
	list path '/root'
	list exclude '/etc/restic'
	option keep_daily '14'
	option schedule '30 2 * * *'
```

Then create the two credential files by hand:

```sh
umask 077
mkdir -p /etc/restic
head -c 32 /dev/urandom | base64 | tr -d '\n' > /etc/restic/password
cat > /etc/restic/env <<'ENV'
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
ENV
/usr/sbin/restic-job init
/etc/init.d/restic-backup enable
/etc/init.d/restic-backup reload
```

`restic-job init` creates the repository once (or use **Initialise repository** on the
Overview page). A backup never creates one: see the design note on exit code 10 below for
why that matters on a router with removable storage.

`enable` puts the scheduler in the boot sequence and `reload` rewrites the crontab from
`/etc/config/restic` and starts it. The schedules are read by this package's **own** crond,
not by the system one, so writing the crontab file alone (`sync_cron`) leaves nothing
running: the page would show a schedule and no backup would ever happen. Turning the app on
in Settings does the same two steps through the init script. After the service is disabled
and the router rebooted, nothing is watching for config changes, so a change made with
`uci commit` on the command line needs `/etc/init.d/restic-backup reload` (the Settings page
already does this).

### Credentials are not stored in UCI, on purpose

`/etc/config/*` is world-readable, and it is copied verbatim into the archive that LuCI's
**Backup / Flash Firmware** page hands to a browser. A secret typed into UCI is therefore
exported on every config download. This app stores only the *paths* to two root-owned `0600`
files and reads them at run time.

### Back up the repository password somewhere else

It is the one value that cannot be recovered from the backup it protects. Lose it and every
snapshot in the repository is permanently unreadable — there is no recovery path and no
support channel. Put a copy in a password manager before the first run.

### Survive a firmware upgrade

From 1.4.0 the package looks after this itself; no `/etc/sysupgrade.conf` edit is needed. At
install time its uci-defaults script adds these paths to `/etc/sysupgrade.conf` once (never
duplicated) inside a marked block (`# BEGIN luci-app-restic` … `# END luci-app-restic`), and
uninstall removes only that block — an administrator's own `/etc/restic/` line or other
entries are left alone:

- `/etc/restic/` — password and env credentials, state files, scheduler crontab and the
  private apk keys directory (`/etc/restic/apk-keys/`);
- `/usr/share/luci-app-restic/feed` — the package feed URL (outside `repositories.d`, so owut
  never sends it to the ASU server);
- `/etc/init.d/luci-app-restic-reinstall` and its boot link
  `/etc/rc.d/S99luci-app-restic-reinstall` — the first-boot reinstall hook.

The package still ships `/lib/upgrade/keep.d/luci-app-restic` with the same list.
`/etc/config/restic` is a package conffile and is kept without being listed. base-files'
`/sbin/sysupgrade` reads `/etc/sysupgrade.conf` and `/lib/upgrade/keep.d/*` in
`list_static_conffiles()` (`sbin/sysupgrade:165-171`) as part of
`build_list_of_backup_config_files()` (`sbin/sysupgrade:173-179`) and restores those files
after flashing. The `/etc/sysupgrade.conf` lines matter for a second upgrade in a row after a
stock image has already removed the package and its `keep.d` entry.

A sysupgrade to a stock image removes restic and luci-app-restic (the image does not contain
them). On the next boot the kept hook runs at the end of boot (`START=99`, after the network
service). If both packages are already installed it logs "nothing to do" and returns.
Otherwise it logs every step to syslog, refreshes the copies of the official keys in the
private keys directory, waits for the feed with backoff (5, 10, 20 and 40 seconds between
five attempts, then gives up with a log line), and runs
`apk add --repository <url> --keys-dir /etc/restic/apk-keys restic luci-app-restic`. It then
restores the scheduler (`enable` + `reload`). It never writes `/etc/config/restic` or the
credentials in `/etc/restic/`: apk keeps the existing conffile and the credentials and state
are left as they are. The reinstall does regenerate the crontab and state directory inside
`/etc/restic/`. Uninstalling the package removes the feed file, the sysupgrade.conf lines and
the private keys directory (no stray feed or key), and leaves `/etc/config/restic` and the
`/etc/restic/` credentials alone.

Before 1.4.0 (or for extra paths of your own) add them to `/etc/sysupgrade.conf` by hand;
`/etc/restic/` was the one this app needs.

### Firmware upgrades with owut

With the feed out of `/etc/apk/repositories.d`, a firmware upgrade with `owut` is one standard
command:

```sh
owut upgrade --remove luci-app-restic,restic
```

The comma-separated `--remove` list is needed for two unrelated reasons that both apply on
OpenWrt 25.12.6: `owut check`/`upgrade` otherwise refuses because `luci-app-restic` is not in
the target's official feeds ("packages missing in target version"), and `restic` in the build
list makes the ASU server's apk image builder fail ("Impossible package selection: missing
(openwrt:section)", from a tag in the package metadata). `--remove` takes one comma-separated
list and may be used once per invocation. Removing both from the image is harmless: the kept
hook reinstalls them from the feed on first boot. No file has to be moved out of
`/etc/apk/repositories.d` because the package never puts its feed there.

After the reboot the kept hook refreshes the official key copies, runs `apk add --repository
<url> --keys-dir /etc/restic/apk-keys restic luci-app-restic` using the URL file and private
key that survived the upgrade, restores the scheduler, and the next scheduled backup runs with
`/etc/config/restic` and `/etc/restic/` intact. If the feed is unreachable on that first boot
the hook gives up after its retries; the kept files stay in place for the next boot or
upgrade. (This is the recipe tested in the VM.)

## Example: back up to Cloudflare R2 (or any S3)

A complete setup from an empty router to a first snapshot. Use real values for the
placeholders (shown in capitals); the ones here are invented.

### 1. Create the bucket and a bucket-scoped API token

1. In the Cloudflare dashboard open **R2 Object Storage** → **Create bucket**. Name it e.g.
   `router-backups` (location hint: nearest region).
2. Note the **Account ID**, shown on the R2 overview page and in the bucket's settings, and
   the **S3 API endpoint**, shown on the bucket's settings page as
   `https://<ACCOUNT_ID>.r2.cloudflarestorage.com`. That endpoint plus the bucket name is the
   repository URL.
3. **R2 Object Storage → Manage R2 API Tokens → Create API token**. Give it a name, choose
   **Object Read & Write** and set **Specify bucket(s)** to `router-backups` only. Create it
   and copy the **Access Key ID** and **Secret Access Key** (the secret is shown once). The
   router gets no access to any other bucket with this token.

### 2. Write the password and credentials files

On the router, as root. The password is a new random value for restic to encrypt the
repository with (not your Cloudflare password); `restic` reads the whole file, so it must
hold the password and nothing else.

```sh
umask 077
mkdir -p /etc/restic
printf '%s\n' 'REPLACE_WITH_A_LONG_RANDOM_REPOSITORY_PASSWORD' > /etc/restic/password
cat > /etc/restic/env <<'ENV'
AWS_ACCESS_KEY_ID=REPLACE_WITH_R2_ACCESS_KEY_ID
AWS_SECRET_ACCESS_KEY=REPLACE_WITH_R2_SECRET_ACCESS_KEY
ENV
chown root:root /etc/restic /etc/restic/password /etc/restic/env
chmod 700 /etc/restic
chmod 600 /etc/restic/password /etc/restic/env
```

The env file is sourced by `restic-job` with `set -a`, so `KEY=value` lines become the
environment variables restic's S3 backend reads. Keep a copy of the password outside the
router before the first run.

### 3. Write the config

The same fields are in **Settings** in the web UI: Repository = the `s3:https://…` URL,
Password file = `/etc/restic/password`, Credentials file = `/etc/restic/env`, Cache
directory = a persistent directory (a USB disk mount, not `/tmp`, so restic does not
re-download the index after every reboot), and one job with its paths and schedule. As a
file, `/etc/config/restic`:

```
config restic 'globals'
	option enabled '1'
	option repository 's3:https://REPLACE_WITH_ACCOUNT_ID.r2.cloudflarestorage.com/router-backups'
	option password_file '/etc/restic/password'
	option env_file '/etc/restic/env'
	option cache_dir '/mnt/usb/restic-cache'
	option notify_command ''

config job 'system'
	option enabled '1'
	list path '/etc'
	list path '/root'
	list exclude '/etc/restic'
	option tag 'system'
	option schedule '30 2 * * *'
	option keep_daily '14'
	option keep_weekly '8'
	option keep_monthly '12'

config check 'integrity'
	option enabled '1'
	option read_data_subset '5%'
	option schedule '10 3 * * 1'
```

`list exclude '/etc/restic'` keeps the password and credentials files out of the backup
(they are also excluded from being restored into a fresh router). Every option name above
is what the runner reads: globals `enabled`, `repository`, `password_file`, `env_file`,
`cache_dir`, `notify_command` (and the optional `state_dir`); job `enabled`, `path`,
`exclude`, `tag`, `schedule`, `exclude_caches`, `pre_command`, `keep_last`, `keep_daily`,
`keep_weekly`, `keep_monthly`, `keep_yearly`; check `enabled`, `read_data_subset`,
`schedule`.

### 4. Initialise, run once, and check

```sh
/etc/init.d/restic-backup enable
/etc/init.d/restic-backup reload     # or turn Enabled on and Save & Apply in Settings
/usr/sbin/restic-job init           # creates the repository; says "already exists" after that
```

Then on **Overview**: the version line shows `luci-app-restic 1.4.0 · restic …`; press
**Run now** on the `system` row (or `ubus call luci.restic run '{"job":"system"}'`). The row
goes to running and then OK with "backup and retention completed", and **Log** shows restic's
output. **Snapshots** then lists the new snapshot with host, tags, paths and size. Wrong
password or missing credentials show as a failed run with restic's error in the log (exit
12 is a wrong repository password).

Restore is always from the shell, e.g.
`restic restore latest --target /tmp/restore` with `RESTIC_REPOSITORY` and
`RESTIC_PASSWORD_FILE` set as in the config (see **Disaster recovery**).

### AWS S3 instead of R2

Same config with `option repository 's3:https://s3.<REGION>.amazonaws.com/ROUTER_BUCKET'`
(or `s3:s3.amazonaws.com/ROUTER_BUCKET`), an IAM user limited to that bucket with
`AmazonS3FullAccess`-equivalent permissions on it, and the same
`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` lines in `/etc/restic/env`. Add
`AWS_DEFAULT_REGION=<REGION>` to the env file if the region is not in the URL.

### Backblaze B2 instead of R2

Create a bucket and an application key limited to it; set
`option repository 'b2:ROUTER_BUCKET'` (or `b2:ROUTER_BUCKET:/prefix`) and put
`B2_ACCOUNT_ID` (the key ID) and `B2_ACCOUNT_KEY` (the application key) in `/etc/restic/env`.

## Disaster recovery

The steps below were tested end to end on OpenWrt 25.12.6 x86-64 in a VM: config wipe and
reboot, and a full reflash of a fresh router image, then restore and a byte-for-byte
compare.

1. Install OpenWrt (a fresh flash or sysupgrade is fine), then install this package,
   `restic` and `jsonfilter` as in **Install from a release**.
2. Put the repository password back in `/etc/restic/password` (root-owned, mode `0600`, one
   line) and, for S3/B2-style backends, the credentials in `/etc/restic/env`. The password
   is excluded from the backup on purpose, so it must come from your own copy.
3. Point the repository at the same URL or path. In **Settings** fill in Repository,
   Password file and Credentials file, or:
   ```sh
   uci set restic.globals.repository='s3:https://REPLACE_WITH_ACCOUNT_ID.r2.cloudflarestorage.com/router-backups'
   uci set restic.globals.password_file='/etc/restic/password'
   uci set restic.globals.env_file='/etc/restic/env'
   uci commit restic
   ```
   A local USB repository must be mounted first (e.g. `/dev/sdb` on `/mnt/repo`); if the
   path is not there, `restic-job init` and backups refuse to create a repository there and
   say so. On an existing repository `restic-job init` reports that it already exists.
4. List and restore (from the shell; the password and repository come from the same
   variables `restic-job` exports):
   ```sh
   export RESTIC_REPOSITORY='s3:https://REPLACE_WITH_ACCOUNT_ID.r2.cloudflarestorage.com/router-backups'
   export RESTIC_PASSWORD_FILE=/etc/restic/password
   restic snapshots
   restic restore latest --target /tmp/restore     # or give a snapshot ID instead of latest
   ```
   Restoring to a scratch directory first lets you check the files and copy back only what
   you need (`restic restore <id> --target /` writes over the live tree).
5. Re-enable the backup on the recovered router: `/etc/init.d/restic-backup enable` and
   `/etc/init.d/restic-backup reload` (or turn Enabled on in Settings), then check the
   Overview and a **Run now**.
6. If the router was reflashed, install this package again as in **Install from the signed
   feed** or **Install from a release**; it adds its keep lines to `/etc/sysupgrade.conf` at
   install (see **Survive a firmware upgrade**). The verified backups live at the backend and
   are not affected by flashing the router.

## Design notes

**The system crontab is never touched.** `/etc/crontabs/root` is a single shared file that
OpenWrt, other packages and the administrator all write to by hand. A package that rewrites
it — however well-marked its block — is one sed expression away from deleting somebody
else's jobs, and the damage is silent. This package runs **its own `crond`** over **its own
directory**, `/etc/restic/crontabs/`.

That needs a directory rather than just a file, because BusyBox `crond` drops privileges to
the user its crontab is *named for*. Verified on hardware: `/etc/crontabs/nobody` ran its job
as `nobody`, and a file named for a non-existent user is skipped with `ignoring file 'X' (no
such user)` — silently, from the schedule's point of view. A `restic` user could not read a
root-owned `0600` password file. `crond -c DIR` with the file named `root` inside it gives a
root job in a file nothing else writes to; also verified on hardware, running alongside the
system crond without disturbing it. The cost is one extra BusyBox process, ~1.3 MB VSZ shared.

A side effect worth having: `enabled` now means something real. The init script supervises an
actual process under procd, so start/stop/status describe a daemon rather than describing
whether some lines are present in a file somebody else owns.

**One implementation, two callers.** The web UI never invokes restic directly; it calls
`/usr/sbin/restic-job`, the same program cron calls, and reads the JSON state files that
program writes. A job started from the browser and a job started at 02:30 are the same job
with the same state file, rather than the UI reporting on a code path only the UI takes.

**The state files are persistent** (`/etc/restic/state`, or `globals.state_dir`). Until 1.3.1
they were in `/var/run/restic`, in RAM, and every reboot reset every job to "never run". For a
weekly integrity check that meant up to a week of a page saying the check had never run, while
the syslog showed it passing every Monday. A record still at "running" from before the
current boot is reported as interrupted, since that run cannot still be going.

**Read and write are separate ACLs.** `luci-app-restic` grants status, snapshots and logs.
`luci-app-restic-control` additionally grants run, check, init and unlock (and reloading the
scheduler from Settings). They are split because `forget --prune` **deletes snapshots** and
`unlock` can override a lock protecting a live run — an operator should be able to watch
backups without being able to destroy one.

**An error is never rendered as a zero.** "No snapshots" and "cannot reach the repository"
are different answers and get different screens. Reporting an unreachable backend as an
empty list would be a lie in the reassuring direction, which is the worst kind a backup tool
can tell. In the same spirit, one unreadable state file is shown as a failed row of its own
rather than breaking the whole page.

**A failing `notify_command` must not fail the job; a failing `pre_command` must.** They look
like symmetric hooks and their contracts are deliberately opposite. Notify runs after the
work is done, so a backup that succeeded must not be recorded as failed because the thing
watching it was unreachable; it is called as
`sh -c "<notify_command> \"$1\" \"$2\" \"$3\""` with `<backup|check> <ok|fail> <message>`,
so the value may be a command line (the Settings placeholder shows a working `curl` form
that posts the message). `pre_command` stages data that cannot be copied safely while live
— the canonical case is `sqlite3 db ".backup"`, since a mid-write copy can capture a torn
page and restore as a corrupt database. If that fails and the backup runs anyway, the
snapshot looks complete, reports success, and is missing exactly the data the hook existed
to protect. You find out at restore time.

**`restic forget` with an empty policy deletes everything.** So an unset retention field
means "do not apply this class", and when no class is set at all the runner skips `forget`
entirely rather than passing an empty policy through. A `0` is treated as unset as well:
restic itself treats a zero keep-count as unspecified and fails the run when it is the only
one.

**Retention is scoped to the job's tag.** `restic forget` on its own considers the whole
repository and groups snapshots by host and path list, not by tag, so two jobs backing up the
same directory with different policies would prune each other. The runner passes `--tag` with
the job's tag. Changing a job's tag therefore stops its retention from covering snapshots made
under the old tag; they accumulate rather than being removed.

**A backup or check never creates a repository; `restic-job init` is the only thing that
does.** "Repository does not exist" (restic exit 10) is also what an unmounted disk, an
unreachable share or a mistyped path looks like: `restic cat config` says exactly the same thing
about an empty directory as about a path that is not there. A runner that answered exit 10 with
`restic init` would create a brand-new repository at the wrong place, upload into it, exit 0 and
record a successful backup -- while the history it was meant to protect was never touched. A
check run would be worse, initialising an empty repository and then reporting that the integrity
check passed. So a scheduled run fails with "repository not found at … -- is it mounted?" and the
repository is created once, deliberately, with `restic-job init` (or the button on the Overview
page). That action is idempotent: on an existing repository it reports so and writes nothing.
A wrong password is exit 12 and anything else is some other fault; none of them are treated as
"create one".

**State files, logs and the crontab are root-only.** The runner sets `umask 077`, creates its
state and log directories mode 0700 and tightens files that predate that; the crontab is 0600
inside `/etc/restic/crontabs`. A credential file that is readable by more than root is
reported in the log and in the job's message instead of being silently accepted.

**Never pipe `restic`, `apk` or `git` into `head` or `grep -q`.** The reader exits after one
line, the tool takes SIGPIPE and can die before it releases its repository lock (that once
left stale locks behind); the pipeline still reports the reader's success. The scripts use
`sed -n 1p` or write to a file, and a test checks the package for the pattern.

## Known limitations

- **No restore button.** Restores are `restic restore <id> --target /path` from the shell.
  A one-click restore on a router web page overwrites files and is a footgun, not a feature.
- **Exclude patterns cannot contain spaces.** They are passed as `--exclude=` tokens through
  a POSIX shell without arrays.
- **No progress bar.** restic's progress output is not machine-readable per-line without
  `--json`, and the state file is written at start and finish only.
- Tested on OpenWrt 25.12 (`mediatek/filogic`, aarch64) and 25.12.6 x86-64 (in a VM) with
  restic 0.17.3. Reports from other targets and restic versions are welcome.
- **OpenWrt 25.12 only.** No 24.10 package is shipped: 24.10's feed carries restic 0.16.4,
  which lacks the exit codes above (tested in a 24.10.8 x86-64 VM; `restic-job init` failed
  with "cannot open repository (restic exit 1)").

## License

GPL-2.0-only, matching LuCI.
