include $(TOPDIR)/rules.mk

PKG_NAME:=dashboard-core
DASHBOARD_ROOT_MK:=$(wildcard $(CURDIR)/../Makefile)
PKG_VERSION:=$(if $(DASHBOARD_ROOT_MK),$(strip $(shell sed -n 's/^PKG_VERSION:=//p' $(DASHBOARD_ROOT_MK))),0.3.2)
PKG_RELEASE:=1

include $(INCLUDE_DIR)/package.mk

define Package/dashboard-core
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Dashboard unified backend
  DEPENDS:=+libpthread
endef

define Package/dashboard-core/description
  Local HTTP backend for luci-app-dashboard.
endef

define Build/Prepare
	$(call Build/Prepare/Default)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Compile
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) \
		-o $(PKG_BUILD_DIR)/dashboard-core \
		$(PKG_BUILD_DIR)/dashboard_core.c -lpthread
endef

define Package/dashboard-core/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/dashboard-core $(1)/usr/bin/dashboard-core
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/dashboard-core.init $(1)/etc/init.d/dashboard-core
endef

define Package/dashboard-core/postinst
#!/bin/sh
if [ -x "$${IPKG_INSTROOT}/etc/init.d/dashboard-core" ]; then
	IPKG_INSTROOT="$${IPKG_INSTROOT}" "$${IPKG_INSTROOT}/etc/init.d/dashboard-core" enable 2>/dev/null || true
fi
if [ -z "$${IPKG_INSTROOT}" ] && [ -x /etc/init.d/dashboard-core ]; then
	/etc/init.d/dashboard-core restart 2>/dev/null || true
fi
exit 0
endef

$(eval $(call BuildPackage,dashboard-core))
