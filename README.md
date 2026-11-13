# luci-app-restic

A LuCI web interface for [restic](https://restic.net/) on OpenWrt: repository status,
snapshot browsing, scheduled backups and integrity checks, all driven from UCI.

OpenWrt packages `restic` but has never shipped a LuCI front end for it. Of the 103
`luci-app-*` packages in the 25.12 feed, none covers backup at all. This fills that gap.

<!-- Screenshots go here once the package has run on a second device. -->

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

## What it does

- **Overview** — per-job status, when each last ran, how long it took, and the last message.
  A "Run now" button per job, a log viewer, and a separated control for clearing stale locks.
- **Snapshots** — the list restic itself reports, newest first, with host, tags, paths and size.
- **Settings** — repository, credential file paths, cache directory, backup jobs with paths,
  excludes and retention, and the integrity-check schedule.

Backends are whatever your restic build supports: S3 and S3-compatible (Cloudflare R2,
Backblaze B2, MinIO, Wasabi), SFTP, REST server, or a local path such as a USB disk.

## Install

### Build the package (this is the supported way)

```sh
git clone https://github.com/farmall856/luci-app-restic.git
cd luci-app-restic
./build.sh                                   # defaults to 25.12.5, mediatek/filogic
RELEASE=25.12.5 TARGET=ath79/generic ./build.sh
```

`build.sh` fetches the official OpenWrt SDK for that target, **verifies its sha256 against
the published `sha256sums` before unpacking** — it is a toolchain that will execute on your
machine — installs the luci feed, and leaves the package in `dist/`. Copy it to the router
and `apk add ./luci-app-restic-*.apk`, together with `restic` and `jsonfilter`.

Host build dependencies: `zstd wget make gcc python3 git rsync unzip file`. `wget`
specifically must be **GNU** wget — the SDK tests `wget --version | grep GNU`, so curl does
not substitute, and `FORCE=1` does not override that check.

### Signing

`build.sh` signs with the key the SDK generates at extraction time, which is **ephemeral** —
a fresh SDK download produces a different key. So the resulting package installs with
`apk add --allow-untrusted ./luci-app-restic-*.apk` and nothing more.

That is fine for building your own, and **not** fine for distributing. Publishing this
properly needs a stable signing key whose public half consumers add to `/etc/apk/keys/`.
Until that exists, treat `--allow-untrusted` plus a published sha256 as the honest story
rather than pretending the signature means something.

Note that `UNTRUSTED signature` from apk has two completely different causes and the message
does not distinguish them: a package signed by a key you do not trust (this case, fixed by
the key or by `--allow-untrusted`), and a file that is not a package at all (see below).

### Trying it without the SDK

```sh
./install.sh --dry-run     # show what would be written
./install.sh
./uninstall.sh             # add --purge to remove /etc/config/restic too
```

`install.sh` copies the files into place after validating every JSON file with the router's
own `jsonfilter` and every script with `sh -n`, then reloads rpcd and verifies `luci.restic`
is actually on ubus before declaring success. That last check matters: a malformed rpcd ACL
does not break this page, it breaks **rpcd**, and broken rpcd breaks all of LuCI including
the page you would use to fix it.

**This is a development convenience, not a release.** `apk` does not know the files exist, so
`apk upgrade` will not touch them, and a sysupgrade removes everything outside `/etc` unless
listed in `/etc/sysupgrade.conf`. Build the package for anything you intend to keep.

### Do not feed the source tarball to apk

A source archive handed to `apk add` or to LuCI's **Upload Package…** button fails with:

```
ERROR: /tmp/luci-app-restic.tar.gz: UNTRUSTED signature
```

That reads like a signing-key problem and actually means *this is not a package* — no
`.PKGINFO`, no signature section. `--allow-untrusted` does not help, because there is no
package metadata to trust.

## Configuration

Everything lives in `/etc/config/restic`, and the web UI writes the same file. A minimal
setup is a repository, a password file, and one job:

```
config restic 'globals'
	option enabled '1'
	option repository 's3:https://ACCOUNT.r2.cloudflarestorage.com/my-bucket'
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
/etc/init.d/restic-backup sync_cron
```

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

OpenWrt preserves only what `/lib/upgrade/keep.d/*` lists plus `/etc/sysupgrade.conf`. On a
stock system **neither covers `/etc/crontabs` or `/etc/restic`** — so a sysupgrade silently
removes both the schedule and the credentials, and the router comes back up looking healthy
with its backup quietly turned off. Add them:

```
/etc/restic/
/etc/crontabs/
```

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
`luci-app-restic-control` additionally grants run, check and unlock. They are split because
`forget --prune` **deletes snapshots** and `unlock` can override a lock protecting a live
run — an operator should be able to watch backups without being able to destroy one.

**An error is never rendered as a zero.** "No snapshots" and "cannot reach the repository"
are different answers and get different screens. Reporting an unreachable backend as an
empty list would be a lie in the reassuring direction, which is the worst kind a backup tool
can tell.

**A failing `notify_command` must not fail the job; a failing `pre_command` must.** They look
like symmetric hooks and their contracts are deliberately opposite. Notify runs after the
work is done, so a backup that succeeded must not be recorded as failed because the thing
watching it was unreachable. `pre_command` stages data that cannot be copied safely while
live — the canonical case is `sqlite3 db ".backup"`, since a mid-write copy can capture a
torn page and restore as a corrupt database. If that fails and the backup runs anyway, the
snapshot looks complete, reports success, and is missing exactly the data the hook existed to
protect. You find out at restore time.

**`restic forget` with an empty policy deletes everything.** So an unset retention field
means "do not apply this class", and when no class is set at all the runner skips `forget`
entirely rather than passing an empty policy through.

**Only exit code 10 initialises a repository.** That code means "repository does not exist".
A wrong password is 12 and anything else is some other fault; initialising on those would
create a second repository alongside the real one, which then appears to work while the
history it was meant to protect sits unreferenced at the backend.

## Known limitations

- **No restore button.** Restores are `restic restore <id> --target /path` from the shell.
  A one-click restore on a router web page overwrites files and is a footgun, not a feature.
- **Exclude patterns cannot contain spaces.** They are passed as `--exclude=` tokens through
  a POSIX shell without arrays.
- **No progress bar.** restic's progress output is not machine-readable per-line without
  `--json`, and the state file is written at start and finish only.
- Tested on OpenWrt 25.12 (`mediatek/filogic`, aarch64) with restic 0.17.3. Reports from
  other targets and restic versions are welcome.

## License

GPL-2.0-only, matching LuCI.
