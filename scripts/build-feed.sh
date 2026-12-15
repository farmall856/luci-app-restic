#!/bin/sh
# Build the signed package feed (for GitHub Pages) from the signed apks in dist/.
#
#   scripts/build-feed.sh [OUTDIR]      OUTDIR defaults to dist/feed
#
# Output in OUTDIR:
#   packages.adb            the v3 repository index, signed with the project key
#   luci-app-restic-*.apk   the packages from dist/ (re-signed with the same key)
#   luci-app-restic.pem     the public key, served next to the index for the private keys dir
#
# Public key and index URLs (the index URL is shipped in /usr/share/luci-app-restic/feed; the
# public key goes in /etc/restic/apk-keys/luci-app-restic.pem and is passed with --keys-dir):
#   https://farmall856.github.io/luci-app-restic/packages.adb
#   https://farmall856.github.io/luci-app-restic/luci-app-restic.pem
#
# Key: $SIGNING_KEY (default ~/.config/luci-app-restic-signing/luci-app-restic-key.pem) and
# $SIGNING_PUBKEY (default ~/.config/luci-app-restic-signing/luci-app-restic.pem).
# apk-tools 3 (adbsign/mkndx): $APK_BIN, else the newest SDK's apk under ~/.cache/openwrt-sdk,
# else `apk` from PATH.
set -eu

SRC=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$SRC/dist/feed}
KEY=${SIGNING_KEY:-$HOME/.config/luci-app-restic-signing/luci-app-restic-key.pem}
PUB=${SIGNING_PUBKEY:-$HOME/.config/luci-app-restic-signing/luci-app-restic.pem}

[ -f "$KEY" ] || { echo "build-feed: signing key not found: $KEY" >&2; exit 1; }
[ -f "$PUB" ] || { echo "build-feed: public key not found: $PUB" >&2; exit 1; }
case "$(stat -c %a "$KEY")" in
	600|400) ;;
	*) echo "build-feed: $KEY must be mode 600 or 400 (it is $(stat -c %a "$KEY"))" >&2; exit 1 ;;
esac

APK=${APK_BIN:-}
if [ -z "$APK" ]; then
	for cand in "$HOME"/.cache/openwrt-sdk/openwrt-sdk-*/staging_dir/host/bin/apk; do
		[ -x "$cand" ] && APK=$cand
	done
fi
if [ -z "$APK" ] || [ ! -x "$APK" ]; then
	APK=$(command -v apk 2>/dev/null || true)
fi
[ -n "$APK" ] && [ -x "$APK" ] || {
	echo "build-feed: apk-tools 3 is needed for adbsign/mkndx (set APK_BIN, or run build.sh once so the SDK is unpacked)" >&2
	exit 1
}
case "$("$APK" --version 2>/dev/null || true)" in
	*"apk-tools 3."*) ;;
	*) echo "build-feed: $APK is not apk-tools 3" >&2; exit 1 ;;
esac

rm -rf "$OUT"
mkdir -p "$OUT"
n=0
for f in "$SRC"/dist/luci-app-restic-*.apk; do
	[ -f "$f" ] || continue
	base=$(basename "$f")
	cp "$f" "$OUT/$base"
	"$APK" --allow-untrusted adbsign --sign-key "$KEY" "$OUT/$base"
	chmod 644 "$OUT/$base"
	n=$((n + 1))
done
[ "$n" -gt 0 ] || { echo "build-feed: no dist/luci-app-restic-*.apk; run ./build.sh first" >&2; exit 1; }

cp "$PUB" "$OUT/luci-app-restic.pem"
chmod 644 "$OUT/luci-app-restic.pem"
"$APK" --allow-untrusted mkndx --sign-key "$KEY" --output "$OUT/packages.adb" "$OUT"/*.apk
chmod 644 "$OUT/packages.adb"

# Verify everything the way a router will: a throwaway root whose only trusted key is the
# published public key.
verify=$(mktemp -d)
trap 'rm -rf "$verify"' EXIT INT TERM
mkdir -p "$verify/etc/apk/keys"
cp "$OUT/luci-app-restic.pem" "$verify/etc/apk/keys/luci-app-restic.pem"
"$APK" --root "$verify" verify "$OUT/packages.adb"
for f in "$OUT"/*.apk; do
	"$APK" --root "$verify" verify "$f"
done

echo "feed written to $OUT"
ls -l "$OUT"
