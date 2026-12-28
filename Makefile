# Copyright (C) 2016 Openwrt.org
#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-dashboard
PKG_VERSION:=0.3.2
PKG_RELEASE:=1
PKG_MAINTAINER:=dashboard-community

LUCI_TITLE:=LuCI Dashboard
LUCI_DESCRIPTION:=A lightweight dashboard for OpenWrt system, network, device and traffic status.
# Hard dependencies:
#   +luci-compat: required by luasrc/ Lua controller & template dispatcher on OpenWrt 23.05/24.10/25.x
#   +dashboard-core: local 127.0.0.1:19090 telemetry collector
# Optional runtime enhancements (auto-detected, graceful degradation when absent, not forced):
#   nlbwmon (or nftables inet dashboard_acct) for per-device traffic rate
#   iwinfo for WiFi assoclist signal strength
#   luci-app-oaf / kmod-oaf for L7 DPI app recognition
# Note: rpcd-mod-ucode is not required because no ucode rpcd plugin is shipped.
LUCI_DEPENDS:=+luci-compat +luci-lua-runtime +dashboard-core
LUCI_PKGARCH:=all

LUCI_MINIFY_CSS:=0
LUCI_MINIFY_JS:=0

include $(TOPDIR)/feeds/luci/luci.mk

define Package/luci-app-dashboard/conffiles
/etc/config/dashboard
endef

define Package/luci-app-dashboard/postinst
#!/bin/sh
ROOT="$${IPKG_INSTROOT:-}"
DEFAULT_DIR="/usr/share/luci-app-dashboard/oaf-default"
FEATURE_ROOT="/etc/appfilter"
FEATURE_FILE="$${FEATURE_ROOT}/feature.cfg"
VERSION_FILE="$${FEATURE_ROOT}/version.txt"
ICON_DST="/www/luci-static/resources/app_icons"
DEFAULT_VERSION="v25.9.29"

if [ ! -e "$${ROOT}/etc/config/dashboard" ]; then
	mkdir -p "$${ROOT}/etc/config"
	printf "config main 'main'\n\toption enabled '1'\n" > "$${ROOT}/etc/config/dashboard"
fi

if [ ! -e "$${ROOT}$${FEATURE_FILE}" ] && [ -f "$${ROOT}$${DEFAULT_DIR}/feature.cfg" ]; then
	mkdir -p "$${ROOT}$${FEATURE_ROOT}"
	cp -p "$${ROOT}$${DEFAULT_DIR}/feature.cfg" "$${ROOT}$${FEATURE_FILE}"
	if [ ! -e "$${ROOT}$${VERSION_FILE}" ]; then
		printf '%s\n' "$${DEFAULT_VERSION}" > "$${ROOT}$${VERSION_FILE}"
	fi
fi

if [ -d "$${ROOT}$${DEFAULT_DIR}/app_icons" ]; then
	mkdir -p "$${ROOT}$${ICON_DST}"
	for src_icon in "$${ROOT}$${DEFAULT_DIR}/app_icons/"*; do
		[ -f "$$src_icon" ] || continue
		icon_name="$${src_icon##*/}"
		dst_icon="$${ROOT}$${ICON_DST}/$$icon_name"
		if [ ! -e "$$dst_icon" ]; then
			cp -p "$$src_icon" "$$dst_icon" 2>/dev/null || true
		fi
	done
fi

if [ -z "$${IPKG_INSTROOT}" ]; then
	if [ -x /etc/init.d/dashboard-core ]; then
		/etc/init.d/dashboard-core enable 2>/dev/null || true
		/etc/init.d/dashboard-core restart 2>/dev/null || true
	fi
	/etc/init.d/rpcd reload 2>/dev/null || true
	rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || true
fi

exit 0
endef

# po/zh_Hans/ is intentionally kept in BCP 47 zh_Hans naming required by OpenWrt feeds/luci/luci.mk,
# which automatically maps po/zh_Hans/dashboard.po -> package luci-i18n-dashboard-zh-cn (dashboard.zh-cn.lmo).
define Package/luci-i18n-dashboard-zh-cn/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0

if [ -f /etc/uci-defaults/luci-i18n-dashboard-zh-cn ]; then
	( . /etc/uci-defaults/luci-i18n-dashboard-zh-cn ) || true
	rm -f /etc/uci-defaults/luci-i18n-dashboard-zh-cn
fi

if command -v uci >/dev/null 2>&1; then
	if [ -z "$$(uci -q get luci.languages.zh_cn)" ]; then
		uci -q set luci.languages.zh_cn='简体中文 (Simplified Chinese)'
		uci -q commit luci
	fi
fi

rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null
exit 0
endef

# call BuildPackage - OpenWrt buildroot signature
