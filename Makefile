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
PKG_VERSION:=1.1.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Layton Freeman <layton@f22.me>

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
