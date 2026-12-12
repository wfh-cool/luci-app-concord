include $(TOPDIR)/rules.mk

LUCI_TITLE:=Concord 配置与服务管理面板
LUCI_DESCRIPTION:=Concord 配置与服务轻量管理面板
LUCI_DEPENDS:=+luci-base +rpcd +jshn +jsonfilter +curl +ca-bundle
LUCI_PKGARCH:=all

PKG_LICENSE:=MIT
PKG_NAME:=luci-app-concord
PKG_VERSION:=1.2
PKG_RELEASE:=4

# 允许外部环境变量或 SDK 覆盖版本号
ifneq ($(LUCI_CONCORD_VERSION),)
  PKG_VERSION:=$(LUCI_CONCORD_VERSION)
endif

define Build/Prepare/luci-app-concord
	chmod 0755 $(PKG_BUILD_DIR)/root/usr/libexec/rpcd/luci.concord \
		$(PKG_BUILD_DIR)/root/usr/libexec/concord-panel-worker \
		$(PKG_BUILD_DIR)/root/etc/init.d/concord
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
