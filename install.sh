#!/bin/sh
# Install luci-app-restic from a source tree, without the OpenWrt SDK.
#
#   ./install.sh            install or upgrade
#   ./install.sh --dry-run  show what would be written, change nothing
#
# WHY THIS EXISTS. This package has no compiled component -- it is JavaScript, JSON and
# shell -- so building a signed .apk requires the whole SDK for the target, which is a
# multi-gigabyte download to place about 40 KB of text files. This script does the same job
# for anyone who wants to try the app or develop against it on a live router.
#
# It is NOT a substitute for the package for permanent use: apk will not know these files
# exist, so `apk upgrade` will not touch them and a sysupgrade will remove everything
# outside /etc unless it is listed in /etc/sysupgrade.conf. Build the real package for
# anything you intend to keep.
#
# DO NOT feed the source tarball to `apk add` or to LuCI's "Upload Package..." button. It is
# a plain tar archive, not an apk package: it has no .PKGINFO and no signature, so apk
# rejects it with "UNTRUSTED signature" -- which reads like a key problem and is actually
# "this is not a package". --allow-untrusted does not help, because the file has no package
# metadata to trust in the first place.
set -eu

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

SRC=$(cd "$(dirname "$0")" && pwd)
[ -d "$SRC/root" ] && [ -d "$SRC/htdocs" ] || {
	echo "ERROR: run this from the source tree (no root/ or htdocs/ beside it)" >&2
	exit 1
}

say() { echo "  $*"; }
run() { [ "$DRY" = 1 ] && { say "would: $*"; return 0; }; "$@"; }

# ---- preflight: check BEFORE writing anything -------------------------------------------
#
# A malformed rpcd ACL does not break this page, it breaks rpcd -- and broken rpcd breaks
# ALL of LuCI, including the page you would use to fix it. So the JSON is validated with the
# router's own jsonfilter, not assumed valid because it came from a repository.
echo "Preflight:"
fail=0

for c in jsonfilter uci restic; do
	if command -v "$c" >/dev/null 2>&1; then say "found $c"
	else say "MISSING $c"; fail=1; fi
done

for f in "$SRC"/root/usr/share/rpcd/acl.d/*.json "$SRC"/root/usr/share/luci/menu.d/*.json; do
	if jsonfilter -i "$f" -e '@' >/dev/null 2>&1; then say "valid JSON: ${f#"$SRC"/}"
	else say "INVALID JSON: ${f#"$SRC"/}"; fail=1; fi
done

for f in "$SRC"/root/usr/sbin/restic-job "$SRC"/root/usr/libexec/rpcd/luci.restic \
         "$SRC"/root/usr/bin/luci-app-restic-feed \
         "$SRC"/root/etc/init.d/restic-backup \
         "$SRC"/root/etc/init.d/luci-app-restic-reinstall; do
	if sh -n "$f" 2>/dev/null; then say "parses: ${f#"$SRC"/}"
	else say "SYNTAX ERROR: ${f#"$SRC"/}"; fail=1; fi
done

# An existing /etc/config/restic is the user's, not ours. Overwriting it would silently
# discard a working configuration on what the user thinks is an upgrade.
KEEP_CONFIG=0
[ -f /etc/config/restic ] && { KEEP_CONFIG=1; say "existing /etc/config/restic will be KEPT"; }

CRON_BEFORE=0
[ -f /etc/crontabs/root ] && CRON_BEFORE=$(wc -l < /etc/crontabs/root)
say "crontab lines before: $CRON_BEFORE"

[ "$fail" = 0 ] || { echo "Preflight FAILED -- nothing written."; exit 1; }

# ---- install -----------------------------------------------------------------------------
echo "Installing:"
run mkdir -p /www/luci-static/resources/view/restic
for f in "$SRC"/htdocs/luci-static/resources/view/restic/*.js; do
	run cp "$f" /www/luci-static/resources/view/restic/
	say "-> /www/luci-static/resources/view/restic/$(basename "$f")"
done

for rel in usr/sbin/restic-job usr/libexec/rpcd/luci.restic \
           usr/bin/luci-app-restic-feed \
           etc/init.d/restic-backup etc/init.d/luci-app-restic-reinstall \
           etc/uci-defaults/40_luci-app-restic; do
	run mkdir -p "/$(dirname "$rel")"
	run cp "$SRC/root/$rel" "/$rel"
	run chmod 755 "/$rel"
	say "-> /$rel (755)"
done

for rel in usr/share/luci/menu.d/luci-app-restic.json usr/share/rpcd/acl.d/luci-app-restic.json \
           usr/share/luci-app-restic/feed etc/restic/apk-keys/luci-app-restic.pem \
           lib/upgrade/keep.d/luci-app-restic; do
	run mkdir -p "/$(dirname "$rel")"
	run cp "$SRC/root/$rel" "/$rel"
	run chmod 644 "/$rel"
	say "-> /$rel (644)"
done

if [ "$KEEP_CONFIG" = 0 ]; then
	run cp "$SRC/root/etc/config/restic" /etc/config/restic
	run chmod 644 /etc/config/restic
	say "-> /etc/config/restic"
else
	say "-- /etc/config/restic left alone"
fi

# ---- activate ----------------------------------------------------------------------------
#
# rpcd caches the ACL directory at startup and LuCI caches its menu, so without both of these
# the app is invisible and every call returns "access denied" -- which looks like a broken
# package rather than a stale cache.
echo "Activating:"
# The uci-defaults script is what the package's postinst runs on install: rpcd reload, the LuCI
# caches, the crontab, the 1.3.0 state migration and (when enabled) starting the scheduler. A
# file-based install has to do the same things, and running the same script is the only way to
# keep the two paths from drifting.
run /etc/uci-defaults/40_luci-app-restic
run /etc/init.d/rpcd reload
run rm -f /tmp/luci-indexcache /tmp/luci-indexcache.gz
[ -d /tmp/luci-modulecache ] && run rm -rf /tmp/luci-modulecache

# ---- schedule ----------------------------------------------------------------------------
#
# Enabling the app in Settings only writes /etc/config/restic. The schedules it describes are
# read by this package's OWN crond, which is a procd service and has no /etc/rc.d entry until it
# is enabled once -- so "enabled 1" plus a schedule that never runs is the state a file-based
# install lands in without these two commands. They are skipped when the app is disabled, so an
# upgrade cannot start a scheduler the administrator turned off.
if [ "$(uci -q get restic.globals.enabled 2>/dev/null || echo 0)" = 1 ]; then
	echo "Schedule:"
	run /etc/init.d/restic-backup enable
	# reload rewrites the crontab and starts the daemon; it also stops it if disabled.
	run /etc/init.d/restic-backup reload
	say "scheduler enabled and started"
else
	say "scheduler not started (globals.enabled is 0)"
fi

[ "$DRY" = 1 ] && { echo "Dry run complete. Nothing was written."; exit 0; }

# ---- verify ------------------------------------------------------------------------------
#
# Verifying that rpcd still works matters more than verifying the app appeared: the failure
# this guards against takes the whole web interface down, and the check has to run here
# rather than being left to the user noticing.
echo "Verifying:"
if ubus list luci.restic >/dev/null 2>&1; then
	say "ubus exposes luci.restic"
else
	say "FAILED: luci.restic is not on ubus. rpcd may have rejected the ACL."
	say "Roll back with:  ./uninstall.sh"
	exit 1
fi

CRON_AFTER=0
[ -f /etc/crontabs/root ] && CRON_AFTER=$(wc -l < /etc/crontabs/root)
if [ "$CRON_AFTER" = "$CRON_BEFORE" ]; then
	say "crontab unchanged ($CRON_AFTER lines)"
else
	say "WARNING: crontab went from $CRON_BEFORE to $CRON_AFTER lines -- inspect it"
fi

echo
echo "Installed. Open LuCI -> Services -> Restic Backup."
echo "Nothing is scheduled yet: /etc/config/restic ships with enabled='0'."
echo "Turning it on in Settings enables and starts this package's own crond; the system"
echo "crontab at /etc/crontabs/root is never used."
