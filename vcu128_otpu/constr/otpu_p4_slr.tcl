# S4 P4 (otpu_bcu_sys_p4): the one asynchronous crossing of the returns' SLR path. The returns'
# pop counts (otpu_mem_ret4 pop_g, gray, core_clk) reach the channel's credits over u_rpp's stages
# (core_clk) and its two-flip-flop synchronizer (otpu_mem_ch_p4 g_ext.ep_s1, uclk): one source
# period, bus skew within the smaller period, as otpu_mem_ch_p4.tcl's gray counters. Everything
# else on the path is synchronous: u_rl's 2:1 between uclk and aclk (one MMCM, coincident edges),
# u_rpu in uclk, u_rpc / u_rpp in core_clk. Unmanaged Tcl, implementation only.
set c_core [get_clocks -quiet -of_objects [get_pins -quiet u_mmcm/CLKOUT0]]
set c_u    [get_clocks -quiet -of_objects [get_pins -quiet u_mmcm/CLKOUT1]]
if {[llength $c_core] != 1 || [llength $c_u] != 1} {
  puts "CRITICAL WARNING: \[otpu_p4_slr.tcl\] core_clk / uclk not found"
  return
}
set t_core [get_property PERIOD $c_core]
set k [expr {min($t_core, [get_property PERIOD $c_u])}]
set n 0
for {set j 0} {$j < 8} {incr j} {
  set dst [get_cells -quiet "u_sys/g_ch\[$j\].u_ch/g_ext.ep_s1_reg*"]
  if {![llength $dst]} continue
  set src [get_cells -quiet -hierarchical -filter "NAME =~ u_sys/g_ch\[$j\].u_rpp/st_reg*"]
  set_max_delay -datapath_only -from $c_core -to $dst $t_core
  if {[llength $src]} { set_bus_skew -from $src -to $dst $k }
  incr n
}
puts "INFO: \[otpu_p4_slr.tcl\] $n channels' pop counts constrained"
