#############################################################
#
# fog
#
#############################################################
FOG_VERSION = 1
FOG_SITE = $(TOPDIR)/package/fog
FOG_SITE_METHOD = local
FOG_DEPENDENCIES = parted zstd

define FOG_BUILD_CMDS
	$(MAKE) $(TARGET_CONFIGURE_OPTS) -C $(@D)/src \
	CFLAGS="$(TARGET_CFLAGS)" \
	CXXFLAGS="$(TARGET_CXXFLAGS)" \
	LDFLAGS="$(TARGET_LDFLAGS)"
endef

define FOG_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/src/fogmbrfix $(TARGET_DIR)/bin/fogmbrfix
	$(STRIPCMD) $(STRIP_STRIP_ALL) $(TARGET_DIR)/bin/fogmbrfix
	$(INSTALL) -D -m 0755 $(@D)/src/fogzchunk $(TARGET_DIR)/bin/fogzchunk
	$(STRIPCMD) $(STRIP_STRIP_ALL) $(TARGET_DIR)/bin/fogzchunk
endef

$(eval $(generic-package))
