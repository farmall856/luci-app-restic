#!/usr/bin/env bash
# Build a real, installable OpenWrt package with the official SDK.
#
#   ./build.sh                      build for the default target below
#   TARGET=mediatek/filogic ./build.sh
#   RELEASE=25.12.5 ./build.sh
#
# install.sh exists for trying the app out on a live router without a gigabyte of toolchain.
# This is what produces an artefact fit to distribute: a package apk actually knows about,
# can upgrade, can remove cleanly, and whose contents are recorded in its own database.
# A file-copy install is invisible to apk, is not carried across a sysupgrade, and cannot be
# signed -- so it is a development convenience and never a release.
set -euo pipefail

RELEASE=${RELEASE:-25.12.5}
TARGET=${TARGET:-mediatek/filogic}
SDK_ROOT=${SDK_ROOT:-$HOME/.cache/openwrt-sdk}
SRC=$(cd "$(dirname "$0")" && pwd)
BASE="https://downloads.openwrt.org/releases/${RELEASE}/targets/${TARGET}"

# ---- host prerequisites -------------------------------------------------------------------
#
# The SDK runs its own prereq check, but it does so several hundred lines into a make log and
# reports "Prerequisite check failed" after the build appears to have started. Checking here
# turns that into one line at the top.
#
# wget is the one that catches people out. The SDK tests it as `wget --version | grep GNU`,
# so curl does not substitute and neither does BusyBox wget. This package fetches no sources
# and would never invoke it, but the check is unconditional and `FORCE=1` does NOT override
# it -- neither as an environment variable nor as a make command-line variable, both tried.
# Install it; there is no way around it and no reason to want one, since any package with a
# PKG_SOURCE genuinely needs it.
missing=""
for c in zstd wget make gcc python3 git rsync unzip file; do
	command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
if [ -n "$missing" ]; then
	echo "Missing host build dependencies:$missing" >&2
	echo >&2
	echo "  Arch     sudo pacman -S --needed$missing" >&2
	echo "  Debian   sudo apt install$missing" >&2
	echo "  Fedora   sudo dnf install$missing" >&2
	exit 1
fi

mkdir -p "$SDK_ROOT"
cd "$SDK_ROOT"

# ---- fetch the SDK ------------------------------------------------------------------------
#
# The archive name encodes the compiler and libc, so it is discovered from the directory
# index rather than hardcoded: pinning it here would break silently on the next point release
# and look like a download failure.
SDK_TAR=$(curl -sSf "${BASE}/" | grep -oE 'openwrt-sdk[^"<]*\.tar\.(xz|zst)' | sort -u | head -1)
[ -n "$SDK_TAR" ] || { echo "no SDK found at ${BASE}/" >&2; exit 1; }
SDK_DIR="${SDK_TAR%%.tar.*}"

if [ ! -d "$SDK_DIR" ]; then
	echo "==> downloading $SDK_TAR"
	curl -fL --no-progress-meter -o "$SDK_TAR" "${BASE}/${SDK_TAR}"

	# Verify against the published sha256sums. An SDK is a toolchain that will execute on
	# this machine; taking it on trust because the URL looked right is not good enough.
	echo "==> verifying checksum"
	curl -sSf "${BASE}/sha256sums" | grep " \*${SDK_TAR}\$" > sha.expected
	sha256sum -c sha.expected || { echo "CHECKSUM MISMATCH -- refusing to unpack" >&2; exit 1; }
	rm -f sha.expected

	echo "==> unpacking"
	case "$SDK_TAR" in
		*.zst) tar --zstd -xf "$SDK_TAR" ;;
		*.xz)  tar -xJf "$SDK_TAR" ;;
	esac
	rm -f "$SDK_TAR"
fi

cd "$SDK_DIR"

# ---- feeds -------------------------------------------------------------------------------
#
# luci.mk lives in the luci feed, and the Makefile includes it, so the feed must be installed
# before the package will even parse. Only the feeds actually needed are installed: `-a`
# pulls in thousands of packages and turns a two-minute build into a long one.
#
# THE FEED SEQUENCE BELOW WAS ARRIVED AT EMPIRICALLY. Getting it wrong produces errors that
# all point at the wrong thing, so the reasoning is recorded rather than just the commands.
#
#   Only `luci` + `packages`   ->  lucihttp: fatal error: ucode/module.h: No such file
#                                  cgi-io:   CMake Error: "ubus_include_dir-NOTFOUND"
#     The SDK ships NO core package sources and its target staging_dir has no headers at
#     all. `base` is declared in the SDK's own feeds.conf as
#     `src-git --root=package base .../openwrt.git` and is what supplies ucode, ubus, uci
#     and libubox. Reading those errors as broken dependencies or a broken SDK is the trap;
#     they are a feed that was never fetched.
#
#   `feeds install -a -p base`  ->  uboot-mediatek prereq fails
#     That installs all 312 base packages including bootloaders, which defconfig then
#     selects and tries to build. Install only what LuCI's C dependencies actually link
#     against.
#
# The named set below is the minimum that builds luci-base cleanly: ucode/ubus/uci/libubox
# for lucihttp and cgi-io, iwinfo for rpcd-mod-luci, rpcd and libnl-tiny for their
# dependencies. Everything else resolves from the luci and packages feeds.
if [ ! -d package/feeds/luci ] || [ ! -d package/feeds/base ]; then
	echo "==> updating feeds (base, luci, packages)"
	./scripts/feeds update base luci packages >/dev/null
	./scripts/feeds install ucode ubus uci libubox iwinfo rpcd libnl-tiny >/dev/null
	./scripts/feeds install -a -p luci >/dev/null
fi

# ---- the package --------------------------------------------------------------------------
#
# Copied rather than symlinked. The SDK's build steps write into the package directory, and a
# symlink means those writes land in the source tree and show up as untracked files in git.
echo "==> staging source"
rm -rf package/luci-app-restic
mkdir -p package/luci-app-restic
cp -a "$SRC/Makefile" "$SRC/htdocs" "$SRC/root" package/luci-app-restic/

echo "==> building"
make defconfig >/dev/null
make package/luci-app-restic/compile -j"$(nproc)" V=s 2>&1 | tail -40

# ---- collect --------------------------------------------------------------------------------
mkdir -p "$SRC/dist"
found=0
for f in $(find bin -name 'luci-app-restic*' \( -name '*.apk' -o -name '*.ipk' \) 2>/dev/null); do
	cp "$f" "$SRC/dist/"
	echo "==> $SRC/dist/$(basename "$f")"
	found=1
done
[ "$found" = 1 ] || { echo "BUILD PRODUCED NO PACKAGE -- read the log above" >&2; exit 1; }
sha256sum "$SRC"/dist/* 
