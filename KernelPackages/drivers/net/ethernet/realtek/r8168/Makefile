obj-$(CONFIG_R8168) += r8168.o
r8168-objs += r8168_n.o r8168_asf.o rtl_eeprom.o rtltool.o

ccflags-y += -DCONFIG_SOC_LAN
ccflags-y += -DCONFIG_ASPM
ccflags-y += -DENABLE_S5WOL
ccflags-y += -DCONFIG_DYNAMIC_ASPM
ccflags-y += -DENABLE_GIGA_LITE
# ccflags-y += -DCONFIG_R8168_VLAN  # Need to check if needed

#
# Other options that can be enabled if needed.
#
#
# ENABLE_FIBER_SUPPORT:
# r8168-objs += r8168_fiber.o
# ccflags-y += -DENABLE_FIBER_SUPPORT
#
# ENABLE_REALWOW_SUPPORT:
# r8168-objs += r8168_realwow.o
# ccflags-y += -DENABLE_REALWOW_SUPPORT
#
# ENABLE_DASH_SUPPORT:
# r8168-objs += r8168_dash.o
# ccflags-y += -DENABLE_DASH_SUPPORT
#
# ENABLE_DASH_PRINTER_SUPPORT:
# r8168-objs += r8168_dash.o
# ccflags-y += -DENABLE_DASH_SUPPORT -DENABLE_DASH_PRINTER_SUPPORT
#
# ENABLE_RSS_SUPPORT:
# ccflags-y += -DCONFIG_R8168_NAPI
#
# CONFIG_DOWN_SPEED_100:
# ccflags-y += -DCONFIG_DOWN_SPEED_100
#
# ENABLE_S5_KEEP_CURR_MAC:
# ccflags-y += -DENABLE_S5_KEEP_CURR_MAC
#
# ENABLE_EEE:
# ccflags-y += -DENABLE_EEE
#
# ENABLE_S0_MAGIC_PACKET:
# ccflags-y += -DENABLE_S0_MAGIC_PACKET
#
# CONFIG_DYNAMIC_ASPM:
# ccflags-y += -DCONFIG_DYNAMIC_ASPM
#
# ENABLE_USE_FIRMWARE_FILE:
# r8168-objs += r8168_firmware.o
# ccflags-y += -DENABLE_USE_FIRMWARE_FILE
#
# CONFIG_CTAP_SHORT_OFF:
# ccflags-y += -DCONFIG_CTAP_SHORT_OFF
#
# ENABLE_MULTIPLE_TX_QUEUE:
# ccflags-y += -DENABLE_MULTIPLE_TX_QUEUE
#
# ENABLE_RSS_SUPPORT:
# r8168-objs += r8168_rss.o
# ccflags-y += -DENABLE_RSS_SUPPORT
#
# ENABLE_LIB_SUPPORT:
# r8168-objs += r8168_lib.o
# ccflags-y += -DENABLE_LIB_SUPPORT
#
# DISABLE_WOL_SUPPORT:
# ccflags-y += -DDISABLE_WOL_SUPPORT

