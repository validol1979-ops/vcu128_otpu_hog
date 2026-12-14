# Clock-domain crossings of otpu_mem_ret4 (S4 P4: otpu_mem_ch_p4 EXT_RET's returns beside the
# slice). Unmanaged Tcl, SCOPED_TO_REF otpu_mem_ret4, implementation only: every otpu_afifo
# (g_m[m].u_r's u_order and g_bank[*].u_data) is written in uclk and read in clk; its gray
# pointers one source period + bus skew, a distributed-RAM head read in the other clock the
# destination period (the rules of otpu_mem_ch_p4.tcl / otpu_hbm_port_fast.tcl).
set c_w [get_clocks -quiet -of_objects [get_ports uclk]]
set c_r [get_clocks -quiet -of_objects [get_ports clk]]
if {[llength $c_w] != 1 || [llength $c_r] != 1} {
  puts "CRITICAL WARNING: \[otpu_mem_ret4.tcl\] clocks uclk/clk not found ($c_w / $c_r)"
  return
}
set tw [get_property PERIOD $c_w]
set tr [get_property PERIOD $c_r]
set k  [expr {min($tw, $tr)}]
proc r4_need {objs what} {
  if {[llength $objs] == 0} {
    puts "CRITICAL WARNING: \[otpu_mem_ret4.tcl\] no objects for $what: crossing unconstrained"
  }
  return $objs
}

set r4_ci [current_instance -quiet .]
set fifos [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE == 0 && (ORIG_REF_NAME =~ otpu_afifo* || REF_NAME =~ otpu_afifo*)}]
puts "INFO: \[otpu_mem_ret4.tcl\] [llength $fifos] otpu_afifo instances"
foreach full $fifos {
  set f [get_property NAME $full]
  if {$r4_ci ne "" && [string first "$r4_ci/" $f] == 0} { set f [string range $f [expr {[string length $r4_ci] + 1}] end] }
  set wr1 [r4_need [get_cells -quiet "$f/wgray_r1_reg\[*\]"] "$f wgray_r1"]
  set rw1 [r4_need [get_cells -quiet "$f/rgray_w1_reg\[*\]"] "$f rgray_w1"]
  set_max_delay -datapath_only -from $c_w -to $wr1 $tw
  set_bus_skew -from [get_cells -quiet "$f/wgray_reg\[*\] $f/wbin_reg\[*\]"] -to $wr1 $k
  set_max_delay -datapath_only -from $c_r -to $rw1 $tr
  set_bus_skew -from [get_cells -quiet "$f/rgray_reg\[*\] $f/rbin_reg\[*\]*"] -to $rw1 $k
  set lut [get_cells -quiet -hierarchical -filter "NAME =~ [get_property NAME $full]/mem_reg* && PRIMITIVE_TYPE =~ CLB.LUTRAM.*"]
  if {[llength $lut]} {
    set_max_delay -datapath_only -from $c_w \
      -through [get_pins -quiet -filter {DIRECTION == OUT && IS_LEAF} -of_objects $lut] -to $c_r $tr
  }
}
