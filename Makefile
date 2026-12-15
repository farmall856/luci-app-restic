# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2026 Layton Freeman
#
# Build with the OpenWrt SDK for your target:
#   ./scripts/feeds update -a && ./scripts/feeds install -a
#   cp -r luci-app-restic package/
#   make package/luci-app-restic/compile V=s

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for restic backup
LUCI_DESCRIPTION:=Web interface for restic: repository status, snapshot browsing, \
	scheduled backups and integrity checks, driven from UCI.
LUCI_DEPENDS:=+luci-base +restic +jsonfilter
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-restic
PKG_VERSION:=1.4.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Layton Freeman

# /etc/config/restic is the administrator's file once a repository and a job are set in it, and
# it is NOT a conffile by default. sysupgrade keeps only /etc/sysupgrade.conf, /lib/upgrade/keep.d/*
# and package conffiles, so without this stanza a firmware upgrade restores the shipped default
# (enabled '0', empty repository) and the router comes back looking healthy with its backups
# stopped. Verified against the build system: package-pack.mk takes conffiles from this define and
# records them in /lib/apk/packages/<pkg>.conffiles, which is the list base-files' sysupgrade reads
# for "changed conffiles"; /lib/upgrade/keep.d is written only for conffiles the package does not
# ship, which is not this case.
define Package/luci-app-restic/conffiles
/etc/config/restic
endef

# On removal, drop what the uci-defaults install script added outside the package's own file
# list: the /etc/sysupgrade.conf keep lines, the private apk keys directory (ours plus copies of
# the official keys), an old global key or repositories.d feed list, and the feed URL file and
# reinstall hook boot links. /etc/config/restic and the rest of /etc/restic/ (password, env,
# state) are left alone.
define Package/luci-app-restic/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	if [ -f /etc/sysupgrade.conf ]; then
		tmp=/tmp/luci-app-restic-sysupgrade.conf.$$$$
		if awk '
			$$0 == "# BEGIN luci-app-restic" {
				if (inblock) bad = 1
				inblock = 1
				next
			}
			$$0 == "# END luci-app-restic" {
				if (!inblock) bad = 1
				inblock = 0
				next
			}
			!inblock { print }
			END { if (inblock || bad) exit 1 }
		' /etc/sysupgrade.conf > "$$tmp"; then
			cat "$$tmp" > /etc/sysupgrade.conf
		else
			echo "luci-app-restic postrm: malformed sysupgrade.conf block; leaving /etc/sysupgrade.conf unchanged" >&2
		fi
		rm -f "$$tmp"
	fi
	if [ -L /etc/restic/apk-keys ] || [ ! -d /etc/restic/apk-keys ]; then
		echo "luci-app-restic postrm: not removing /etc/restic/apk-keys: it is a symlink or not a directory" >&2
	else
		rm -rf /etc/restic/apk-keys
	fi
	rm -f /etc/apk/keys/luci-app-restic.pem \
		/etc/apk/repositories.d/luci-app-restic.list \
		/etc/apk/repositories.d/luci-app-restic.list.apk-new
	rm -f /usr/share/luci-app-restic/feed
	rmdir /usr/share/luci-app-restic 2>/dev/null || true
	rm -f /etc/rc.d/S??luci-app-restic-reinstall /etc/rc.d/K??luci-app-restic-reinstall
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
