obj-$(CONFIG_R8125) += r8125.o
r8125-objs += r8125_n.o rtl_eeprom.o rtltool.o r8125_fiber.o

ccflags-y += -DCONFIG_SOC_LAN
ccflags-y += -DENABLE_FIBER_SUPPORT
ccflags-y += -DCONFIG_ASPM
ccflags-y += -DENABLE_S5WOL
ccflags-y += -DENABLE_TX_NO_CLOSE
ccflags-y += -DENABLE_GIGA_LITE
# ccflags-y += -DCONFIG_R8125_NAPI  # Need to check if needed
# ccflags-y += -DCONFIG_R8125_VLAN  # Need to check if needed

#
# Other options that can be enabled if needed.
#
# ENABLE_REALWOW_SUPPORT:
# r8125-objs += r8125_realwow.o
# ccflags-y += -DENABLE_REALWOW_SUPPORT
#
# ENABLE_DASH_SUPPORT:
# r8125-objs += r8125_dash.o
# ccflags-y += -DENABLE_DASH_SUPPORT
#
# ENABLE_DASH_PRINTER_SUPPORT:
# r8125-objs += r8125_dash.o
# ccflags-y += -DENABLE_DASH_SUPPORT -DENABLE_DASH_PRINTER_SUPPORT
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
# ENABLE_MULTIPLE_TX_QUEUE:
# ccflags-y += -DENABLE_MULTIPLE_TX_QUEUE
#
# ENABLE_PTP_SUPPORT:
# r8125-objs += r8125_ptp.o
# ccflags-y += -DENABLE_PTP_SUPPORT
#
# ENABLE_PTP_MASTER_MODE:
# ccflags-y += -DENABLE_PTP_MASTER_MODE
#
# ENABLE_RSS_SUPPORT:
# r8125-objs += r8125_rss.o
# ccflags-y += -DENABLE_RSS_SUPPORT
#
# ENABLE_LIB_SUPPORT:
# r8125-objs += r8125_lib.o
# ccflags-y += -DENABLE_LIB_SUPPORT
#
# ENABLE_USE_FIRMWARE_FILE:
# r8125-objs += r8125_firmware.o
# ccflags-y += -DENABLE_USE_FIRMWARE_FILE
#
# DISABLE_WOL_SUPPORT:
# ccflags-y += -DDISABLE_WOL_SUPPORT
#
# DISABLE_MULTI_MSIX_VECTOR:
# ccflags-y += -DDISABLE_MULTI_MSIX_VECTOR
#
# ENABLE_DOUBLE_VLAN:
# ccflags-y += -DENABLE_DOUBLE_VLAN
#
# ENABLE_PAGE_REUSE:
# ccflags-y += -DENABLE_PAGE_REUSE
#
# ENABLE_RX_PACKET_FRAGMENT:
# ccflags-y += -DENABLE_RX_PACKET_FRAGMENT

