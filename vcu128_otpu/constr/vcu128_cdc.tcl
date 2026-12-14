# Clock-domain crossings of otpu_vcu128_top outside the P2 memory controller and AXI Clock Converter.
# Unmanaged Tcl, implementation only, read late (Top/otpu1g_s4/list/sources.con), after:
#   constr/otpu_mem_ch_p2.tcl (scoped to otpu_mem_ch_p2:
#     native <-> uclk <-> xclk, as upstream does on the BCU1525),
#   the AXI Clock Converter scoped XDC (the Ethernet bridge's AXI-Lite into core_clk),
#   src/lib/verilog-axis/syn/vivado/axis_async_fifo.tcl and vcu128_eth1g_status.tcl (1G MAC).
# As upstream (boards/bcu1525/constraints/bcu1525_top.tcl): no clock pair is declared
# asynchronous, which would take priority over otpu_mem_ch's set_max_delay -datapath_only.
# Clocks: core_clk, uclk, hclk and clk100 (HBM APB) from one MMCM (related), eth_clk 125 MHz
# (u_mmcm_eth on clk100, related), the PCS's clk125/312/625 from the PHY's ENET_SGMII_CLK
# (eth1g_sgmii constraints), the HBM internals (IP constraints).

proc vcu128_sync_to {pattern} {
    set c [get_cells -quiet -hier -filter "NAME =~ $pattern"]
    if {[llength $c] == 0} {
        puts "CRITICAL WARNING: \[vcu128_cdc.tcl\] no cells '$pattern': crossing unconstrained"
        return
    }
    set_property ASYNC_REG TRUE $c
    set_false_path -to $c
}

# Two-flop synchronizers of quasi-static or single-bit signals: the first stage.
vcu128_sync_to {u_sys/u_board/cal_s1_reg*} ;# HBM calibration (APB clk100) into core_clk (otpu_board)

# The Ethernet reset causes are independently synchronized by xpm_cdc_async_rst.
set c [get_cells -quiet u_mdio/pcs_reset_reg]
if {[llength $c]} { set_false_path -from $c }

# core_clk below 200 MHz (e.g. 180 MHz) is no longer a multiple of clk100: the
# clk100 <-> core_clk paths (HBM APB / xsdb debug, the SYSMON snapshot into u_thermal), timed as
# synchronous at 200 / 100 with a 5 ns budget, keep exactly that budget as a datapath-only bound
# (the same as the ECO of 11.11.2026, tmp/s4_p2_eco185_25b8039/eco.tcl). At 200 MHz nothing changes.
set c_core [get_clocks -quiet -of_objects [get_pins -quiet u_mmcm/CLKOUT0]]
set c_100  [get_clocks -quiet -of_objects [get_pins -quiet u_mmcm/CLKOUT2]]
if {[llength $c_core] == 1 && [llength $c_100] == 1 &&
    abs([get_property PERIOD $c_core] - 5.0) > 0.001} {
    puts "INFO: \[vcu128_cdc.tcl\] core_clk period [get_property PERIOD $c_core] ns: clk100 <-> core_clk datapath-only 5 ns"
    set_max_delay -datapath_only 5.0 -from $c_100 -to $c_core
    set_max_delay -datapath_only 5.0 -from $c_core -to $c_100
}
