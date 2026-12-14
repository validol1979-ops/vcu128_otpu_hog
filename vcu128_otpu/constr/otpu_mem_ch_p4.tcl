# Clock-domain crossings of otpu_mem_ch_p4 (S4 P4: the accelerator's context and three read
# contexts, four controller lanes, otpu_mem_return with four banks). Unmanaged Tcl, scoped to the
# module (SCOPED_TO_REF otpu_mem_ch_p4, implementation only): otpu_mem_ch_p4.tcl's rules with the
# P4 instance names; report_cdc waivers not yet carried over (12.11.2026).
#
# The rules are those of otpu_mem_ch.tcl (see its header): every crossing gets
# set_max_delay -datapath_only, no clock pair is made asynchronous.
#   - level synchronizers (resets, holds, error bit): one source period;
#   - gray-coded write-accept counters: one source period + set_bus_skew;
#   - every otpu_afifo instance, found by its reference name (P4 has 32: u_aq, u_ad, u_xq, u_xd,
#     u_order + g_bank[0..3].u_data in u_ar and u_xr, and per context g_ctx[i].u_a2q and
#     u_order + g_bank[0..3].u_data in g_ctx[i].u_a2r): its two gray
#     pointers (source period, bus skew = the smaller period) and, for a distributed-RAM FIFO,
#     the RAM outputs read asynchronously in the other clock (destination period). A BRAM FIFO
#     (BRAM=1) reads its RAM synchronously in the read clock (a registered head): the RAM's two
#     ports are in their own clocks and no fabric path crosses through it.
# The instance clocks are taken from the pointer registers themselves, so no clock name of the
# top level is assumed.

set c_clk [get_clocks -quiet -of_objects [get_ports clk]]
set c_ucl [get_clocks -quiet -of_objects [get_ports uclk]]
set c_xcl [get_clocks -quiet -of_objects [get_ports xclk]]
set t_clk [get_property -quiet -min PERIOD $c_clk]
set t_ucl [get_property -quiet -min PERIOD $c_ucl]
set t_xcl [get_property -quiet -min PERIOD $c_xcl]
set k_cu  [expr {min($t_clk, $t_ucl)}]
set k_xu  [expr {min($t_xcl, $t_ucl)}]

proc p4_need {objs what} {
  if {[llength $objs] == 0} {
    puts "CRITICAL WARNING: \[otpu_mem_ch_p4.tcl\] no objects for $what: crossing unconstrained"
  }
  return $objs
}

# ---------------------------------------------------------------- resets, holds, the error bit
set_max_delay -datapath_only -from $c_clk -to [p4_need [get_cells -quiet a_rs1_reg] a_rs1] $t_clk
set_max_delay -datapath_only -from $c_xcl -to [p4_need [get_cells -quiet x_rs1_reg] x_rs1] $t_xcl
set_max_delay -datapath_only -from $c_ucl -to [p4_need [get_cells -quiet a_hs1_reg] a_hs1] $t_ucl
set_max_delay -datapath_only -from $c_ucl -to [p4_need [get_cells -quiet x_hs1_reg] x_hs1] $t_ucl
set_max_delay -datapath_only -from $c_ucl -to [p4_need [get_cells -quiet e_s1_reg] e_s1] $t_ucl

# ---------------------------------------------------------------- write-accept counters (gray)
set_max_delay -datapath_only -from $c_ucl -to [p4_need [get_cells -quiet {g_port[*].a_wacc_s1_reg[*]}] a_wacc] $t_ucl
set_max_delay -datapath_only -from $c_ucl -to [p4_need [get_cells -quiet {g_port[*].x_wacc_s1_reg[*]}] x_wacc] $t_ucl
foreach p {0 1 2 3} {
  set_bus_skew -from [get_cells "g_port\[$p\].a_wacc_g_reg\[*\]"] -to [get_cells "g_port\[$p\].a_wacc_s1_reg\[*\]"] $k_cu
  set_bus_skew -from [get_cells "g_port\[$p\].x_wacc_g_reg\[*\]"] -to [get_cells "g_port\[$p\].x_wacc_s1_reg\[*\]"] $k_xu
}

# ---------------------------------------------------------------- every otpu_afifo
set fifos [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE == 0 && (ORIG_REF_NAME =~ otpu_afifo* || REF_NAME =~ otpu_afifo*)}]
puts "INFO: \[otpu_mem_ch_p4.tcl\] [llength $fifos] otpu_afifo instances: $fifos"
# EXT_RET (otpu_bcu_sys_p4): the accelerator's and contexts' returns are otpu_mem_ret4's
# (otpu_mem_ret4.tcl), 12 FIFOs stay here
if {[llength $fifos] != 32 && [llength $fifos] != 12} {
  puts "CRITICAL WARNING: \[otpu_mem_ch_p4.tcl\] expected 32 (12 with EXT_RET) otpu_afifo instances, found [llength $fifos]"
}
# Scoped (SCOPED_TO_REF) the current instance is one otpu_mem_ch_p2 and get_cells -hierarchical
# returns full paths; the per-FIFO lookups below are relative, so strip the instance prefix.
set p4_ci [current_instance -quiet .]
proc p4_rel {name} {
  global p4_ci
  if {$p4_ci ne "" && [string first "$p4_ci/" $name] == 0} {
    return [string range $name [expr {[string length $p4_ci] + 1}] end]
  }
  return $name
}
foreach full $fifos {
  set f [p4_rel [get_property NAME $full]]
  set wg  [get_cells -quiet "$f/wgray_reg\[*\]"]
  set rg  [get_cells -quiet "$f/rgray_reg\[*\]"]
  set wr1 [p4_need [get_cells -quiet "$f/wgray_r1_reg\[*\]"] "$f wgray_r1"]
  set rw1 [p4_need [get_cells -quiet "$f/rgray_w1_reg\[*\]"] "$f rgray_w1"]
  # the FIFO's clocks by its role (otpu_mem_ch_p4: u_aq/u_ad/g_ctx[*].u_a2q clk->uclk, u_xq/u_xd
  # xclk->uclk, u_ar*/g_ctx[*].u_a2r* uclk->clk, u_xr* uclk->xclk), the clocks from the ports
  switch -glob -- $f {
    u_aq - u_ad - g_ctx*.u_a2q    { set cw $c_clk; set cr $c_ucl }
    u_xq - u_xd                   { set cw $c_xcl; set cr $c_ucl }
    u_ar/* - g_ctx*.u_a2r/*       { set cw $c_ucl; set cr $c_clk }
    u_xr/*                        { set cw $c_ucl; set cr $c_xcl }
    default             { set cw {}; set cr {} }
  }
  if {[llength $cw] != 1 || [llength $cr] != 1} {
    puts "CRITICAL WARNING: \[otpu_mem_ch_p4.tcl\] $f: write/read clocks not found ($cw / $cr)"
    continue
  }
  set tw [get_property PERIOD $cw]
  set tr [get_property PERIOD $cr]
  set k  [expr {min($tw, $tr)}]
  # write pointer -> read clock, read pointer -> write clock
  set_max_delay -datapath_only -from $cw -to $wr1 $tw
  set_bus_skew -from [get_cells -quiet "$f/wgray_reg\[*\] $f/wbin_reg\[*\]"] -to $wr1 $k
  set_max_delay -datapath_only -from $cr -to $rw1 $tr
  set_bus_skew -from [get_cells -quiet "$f/rgray_reg\[*\] $f/rbin_reg\[*\]*"] -to $rw1 $k
  # distributed RAM read asynchronously in the read clock (BRAM=0 instances only)
  set lut [get_cells -quiet -hierarchical -filter "NAME =~ [get_property NAME $full]/mem_reg* && PRIMITIVE_TYPE =~ CLB.LUTRAM.*"]
  if {[llength $lut]} {
    set_max_delay -datapath_only -from $cw \
      -through [get_pins -quiet -filter {DIRECTION == OUT && IS_LEAF} -of_objects $lut] -to $cr $tr
  }
}

