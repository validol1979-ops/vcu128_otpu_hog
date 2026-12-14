# VCU128 Rev1.0 (xcvu37p-fsvh2892-2L-e): openTPU, HBM2, 1G Ethernet on the RJ45 (DP83867 SGMII).
# Pins from the VCU128 master XDC (Sources and documents/vcu128/helper/vcu128_Rev1.0_.xdc)
# and UG1302. Clock-domain crossings: constr/vcu128_cdc.tcl (late, implementation only).

# Fabric clocks: QDR4_CLK_100MHZ (U96, SiT9120 100 MHz), bank 69 -> MMCM (core_clk, uclk)
set_property PACKAGE_PIN BJ4 [get_ports QDR4_CLK_100MHZ_P]
set_property PACKAGE_PIN BK3 [get_ports QDR4_CLK_100MHZ_N]
set_property IOSTANDARD DIFF_SSTL12 [get_ports {QDR4_CLK_100MHZ_P QDR4_CLK_100MHZ_N}]
create_clock -name sys_clk100 -period 10.000 [get_ports QDR4_CLK_100MHZ_P]

# HBM reference: DDR4_CLK_100MHZ (U76, "HBM/DDR4 component memory clock"), bank 66
set_property PACKAGE_PIN BH51 [get_ports DDR4_CLK_100MHZ_P]
set_property PACKAGE_PIN BJ51 [get_ports DDR4_CLK_100MHZ_N]
set_property IOSTANDARD DIFF_SSTL12 [get_ports {DDR4_CLK_100MHZ_P DDR4_CLK_100MHZ_N}]
create_clock -name hbm_ref_clk -period 10.000 [get_ports DDR4_CLK_100MHZ_P]

# CPU_RESET (SW4), active high
set_property PACKAGE_PIN BM29 [get_ports CPU_RESET]
set_property IOSTANDARD LVCMOS12 [get_ports CPU_RESET]
set_false_path -from [get_ports CPU_RESET]

# User LEDs, bank 67
set_property PACKAGE_PIN BH24 [get_ports {GPIO_LED[0]}]
set_property PACKAGE_PIN BG24 [get_ports {GPIO_LED[1]}]
set_property PACKAGE_PIN BG25 [get_ports {GPIO_LED[2]}]
set_property PACKAGE_PIN BF25 [get_ports {GPIO_LED[3]}]
set_property PACKAGE_PIN BF26 [get_ports {GPIO_LED[4]}]
set_property PACKAGE_PIN BF27 [get_ports {GPIO_LED[5]}]
set_property PACKAGE_PIN BG27 [get_ports {GPIO_LED[6]}]
set_property PACKAGE_PIN BG28 [get_ports {GPIO_LED[7]}]
set_property IOSTANDARD LVCMOS18 [get_ports {GPIO_LED[*]}]
set_false_path -to [get_ports {GPIO_LED[*]}]

# 1G PHY U62 DP83867 (UG1302 table 27), bank 67 (VCCO 1.8 V): SGMII over LVDS. The 625 MHz
# ENET_SGMII_CLK is created by the eth1g_sgmii IP (create_clock 1.6 ns on its refclk625_p);
# its lane placement (Tx_In_Upper_Nibble 1, TX DIFF_PAIR_1, RX DIFF_PAIR_2) matches these pins.
set_property PACKAGE_PIN BG22 [get_ports ENET_SGMII_IN_P]
set_property PACKAGE_PIN BH22 [get_ports ENET_SGMII_IN_N]
set_property PACKAGE_PIN BJ22 [get_ports ENET_SGMII_OUT_P]
set_property PACKAGE_PIN BK21 [get_ports ENET_SGMII_OUT_N]
set_property PACKAGE_PIN BH27 [get_ports ENET_SGMII_CLK_P]
set_property PACKAGE_PIN BJ27 [get_ports ENET_SGMII_CLK_N]
set_property IOSTANDARD LVDS [get_ports {ENET_SGMII_IN_P ENET_SGMII_IN_N ENET_SGMII_OUT_P ENET_SGMII_OUT_N ENET_SGMII_CLK_P ENET_SGMII_CLK_N}]
set_property DIFF_TERM_ADV TERM_100 [get_ports {ENET_SGMII_OUT_P ENET_SGMII_OUT_N ENET_SGMII_CLK_P ENET_SGMII_CLK_N}]
# MDIO (vcu128_mdio in core_clk, MDC ~2 MHz); the PHY's INT_N/PWDN_N is an input with the FPGA pull-up
# (the board's pull-down kept the PHY powered down in vcu128_opentpu_hog with UNUSEDPIN Pulldown)
set_property PACKAGE_PIN BN27 [get_ports ENET_MDC]
set_property PACKAGE_PIN BG23 [get_ports ENET_MDIO]
set_property PACKAGE_PIN BF22 [get_ports ENET_PDWN_B_I_INT_B_O]
set_property IOSTANDARD LVCMOS18 [get_ports {ENET_MDC ENET_MDIO ENET_PDWN_B_I_INT_B_O}]
set_property PULLUP TRUE [get_ports ENET_PDWN_B_I_INT_B_O]
set_false_path -to [get_ports {ENET_MDC ENET_MDIO}]
set_false_path -from [get_ports {ENET_MDIO ENET_PDWN_B_I_INT_B_O}]
# The RX nibble (T3L) has no clock pin of its own: the PCS instantiates its bitslice 0 for native-mode
# calibration on N0 = BL23, a pin the master XDC names DUMMY_NC (no board net)
set_property PACKAGE_PIN BL23 [get_ports ENET_DUMMY_NC]
set_property IOSTANDARD LVCMOS18 [get_ports ENET_DUMMY_NC]

# Configuration: QSPI MT25QU02G (x4, 32-bit address), as vcu128_opentpu_hog
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 31.9 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.SPI_32BIT_ADDR YES [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.CONFIG.SPI_FALL_EDGE YES [current_design]
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
# Unused pins float: a pull-down held the 1G PHY in power-down in vcu128_opentpu_hog
set_property BITSTREAM.CONFIG.UNUSEDPIN Pullnone [current_design]
