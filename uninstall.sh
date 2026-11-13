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
	echo "  scheduler stopped"
fi
rm -rf /etc/restic/crontabs && echo "  removed /etc/restic/crontabs (this package's own crontab)" 

for f in /www/luci-static/resources/view/restic/overview.js \
         /www/luci-static/resources/view/restic/snapshots.js \
         /www/luci-static/resources/view/restic/settings.js \
         /usr/sbin/restic-job \
         /usr/libexec/rpcd/luci.restic \
         /etc/init.d/restic-backup \
         /usr/share/luci/menu.d/luci-app-restic.json \
         /usr/share/rpcd/acl.d/luci-app-restic.json; do
	[ -e "$f" ] && { rm -f "$f"; echo "  removed $f"; }
done
rmdir /www/luci-static/resources/view/restic 2>/dev/null || true

if [ "$PURGE" = 1 ]; then
	rm -f /etc/config/restic && echo "  removed /etc/config/restic"
	sd=$(uci -q get restic.globals.state_dir 2>/dev/null || echo /etc/restic/state)
	rm -rf "${sd:-/etc/restic/state}" /var/run/restic /var/log/restic && echo "  removed state and logs"
else
	echo "  kept /etc/config/restic (pass --purge to remove it)"
fi

/etc/init.d/rpcd reload
rm -f /tmp/luci-indexcache /tmp/luci-indexcache.gz
[ -d /tmp/luci-modulecache ] && rm -rf /tmp/luci-modulecache
echo "Done. The restic repository and all snapshots are untouched."
