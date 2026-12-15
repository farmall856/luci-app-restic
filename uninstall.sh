#!/bin/sh
# Remove a file-based install of luci-app-restic. Mirrors install.sh.
#
# /etc/config/restic is KEPT by default -- it may hold a repository you still want, and this
# script must never be the reason a configuration is lost. Pass --purge to remove it too.
# Nothing here touches the restic repository or any snapshot.
set -eu

PURGE=0
[ "${1:-}" = "--purge" ] && PURGE=1

echo "Removing:"
# The scheduler first: leaving a crond running over a crontab that calls a script about to
# be deleted would produce a failing job every night with no obvious cause.
if [ -x /etc/init.d/restic-backup ]; then
	/etc/init.d/restic-backup stop >/dev/null 2>&1 || true
	# `enable` put the scheduler in the boot sequence; `disable` takes it out again. Without
	# this the S95 link survived the uninstall and named a script that no longer exists, so
	# every boot tried to start it.
	/etc/init.d/restic-backup disable >/dev/null 2>&1 || true
	echo "  scheduler stopped"
fi
rm -rf /etc/restic/crontabs && echo "  removed /etc/restic/crontabs (this package's own crontab)" 

# Remove what the install script added outside the package's own file list: the /etc/sysupgrade.conf
# keep lines, the private apk keys dir (ours plus copies of the official keys), an earlier global
# key or repositories.d feed list, the feed URL file and the reinstall hook's boot links. The
# helper leaves /etc/config/restic and the rest of /etc/restic/ (credentials, state) alone.
if [ -x /usr/bin/luci-app-restic-feed ]; then
	/usr/bin/luci-app-restic-feed remove || true
	echo "  removed sysupgrade keep lines, private apk keys dir and feed file"
fi
# Belt and braces (and a guard even if the helper was already gone): never rm -rf a symlink or
# non-directory apk-keys path, which would delete inside its target instead.
if [ -L /etc/restic/apk-keys ] || [ ! -d /etc/restic/apk-keys ]; then
	if [ -e /etc/restic/apk-keys ] || [ -L /etc/restic/apk-keys ]; then
		echo "  not removing /etc/restic/apk-keys -- it is a symlink or not a directory"
	fi
else
	rm -rf /etc/restic/apk-keys
fi

for f in /www/luci-static/resources/view/restic/overview.js \
         /www/luci-static/resources/view/restic/snapshots.js \
         /www/luci-static/resources/view/restic/settings.js \
         /usr/sbin/restic-job \
         /usr/libexec/rpcd/luci.restic \
         /usr/bin/luci-app-restic-feed \
         /etc/init.d/restic-backup \
         /etc/init.d/luci-app-restic-reinstall \
         /lib/upgrade/keep.d/luci-app-restic \
         /usr/share/luci-app-restic/feed \
         /usr/share/luci/menu.d/luci-app-restic.json \
         /usr/share/rpcd/acl.d/luci-app-restic.json \
         /etc/uci-defaults/40_luci-app-restic; do
	[ -e "$f" ] && { rm -f "$f"; echo "  removed $f"; }
done
rmdir /www/luci-static/resources/view/restic 2>/dev/null || true
rmdir /usr/share/luci-app-restic 2>/dev/null || true
# Belt and braces for the boot links: if the init script was already gone (or apk removed it
# first) the `disable` above could not run, and the same two links still have to go.
rm -f /etc/rc.d/S??restic-backup /etc/rc.d/K??restic-backup
rm -f /etc/rc.d/S??luci-app-restic-reinstall /etc/rc.d/K??luci-app-restic-reinstall

if [ "$PURGE" = 1 ]; then
	# Read the state directory BEFORE deleting the config that names it -- the previous order
	# made a custom globals.state_dir impossible to find and left it behind silently. And never
	# hand a value straight from a config file to `rm -rf`: a state_dir of "/" or "/etc" is a
	# typo away and BusyBox rm has no --preserve-root. Only the places this package could
	# plausibly have put it are accepted; anything else is reported and left alone.
	sd=$(uci -q get restic.globals.state_dir 2>/dev/null || echo /etc/restic/state)
	[ -n "$sd" ] || sd=/etc/restic/state
	# NORMALISE BEFORE THE ALLOWLIST. The patterns below match the value as written, so
	# `/tmp/..` (which normalises to `/`), `/etc/restic/..` (to `/etc`) and
	# `/mnt/usb/../../etc` all matched a prefix and went to rm -rf as written. Any `..`
	# component is refused outright: no legitimate state_dir contains one.
	case "/$sd/" in
		*/../*)
			echo "  not removing state_dir '$sd' -- it contains a '..' component"
			;;
		*)
			case "$sd" in
				/etc/restic|/etc/restic/*|/tmp/*|/mnt/*|/var/*)
					# NEVER rm -rf THE STATE DIRECTORY. The default is /etc/restic/state,
					# whose parent holds the repository password, the credentials file and
					# the crontab -- a state_dir of /etc/restic would delete all three, and
					# /mnt/<disk> would delete everything on the disk. The package only ever
					# writes <job>.json here, so remove those and then rmdir: rmdir refuses
					# a non-empty directory, so anything else in it is kept with it.
					rm -f "$sd"/*.json
					if rmdir "$sd" 2>/dev/null; then
						echo "  removed $sd"
					else
						echo "  removed state files in $sd (directory kept: it is not empty)"
					fi
					;;
				*)
					echo "  not removing state_dir '$sd' -- not under /etc/restic, /tmp, /mnt or /var"
					;;
			esac
			;;
	esac
	rm -f /etc/config/restic && echo "  removed /etc/config/restic"
	rm -rf /var/run/restic /var/log/restic && echo "  removed runtime state and logs"
else
	echo "  kept /etc/config/restic (pass --purge to remove it)"
fi

/etc/init.d/rpcd reload
rm -f /tmp/luci-indexcache /tmp/luci-indexcache.gz
[ -d /tmp/luci-modulecache ] && rm -rf /tmp/luci-modulecache
echo "Done. The restic repository and all snapshots are untouched."
